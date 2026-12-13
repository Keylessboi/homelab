# Isolated developer environment (docs/devenv.md): user `dev`, a disposable dataset rpool/dev
# (not snapshotted, not replicated), a resource-limited dev.slice and the `devrun` wrapper.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.devenv;
  zfs = "${config.boot.zfs.package}/bin/zfs";

  # Claude Code only on purpose (AGENTS.md stays backend-neutral). Claude loads CLAUDE.md from
  # every ancestor of its working directory, so all sessions under /srv/dev/<project> get it.
  claudeRules = pkgs.writeText "dev-CLAUDE.md" ''
    # Claude rules for /srv/dev (Claude Code only)

    - Act as the lead agent. Delegate every non-trivial task to exactly two subagents on the Sonnet model (Agent tool, model "sonnet"), with separate, non-overlapping scopes and complete briefs. Keep planning, integration, verification and the report to the owner for yourself. Trivial one-command tasks need no delegation.
    - Run all builds and long jobs through `devrun` (dev.slice limits). Never edit /etc/nixos/homelab from dev work: a dirty clone blocks GitOps deploys.
    - Keep large outputs (SDKs, caches, models) under /srv/dev, never in /home or /tmp.
  '';

  devrun = pkgs.writeShellApplication {
    name = "devrun";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      if [ "''${1:-}" = "--status" ]; then
        systemctl status dev.slice --no-pager | grep -E 'Loaded|Active|Tasks|Memory|CPU|IO' || true
        exit 0
      fi

      if [ "$(id -u)" -ne 0 ] && ! id -nG | tr ' ' '\n' | grep -qx wheel; then
        echo "devrun: only root or members of wheel may use it" >&2
        exit 1
      fi

      workdir=${lib.escapeShellArg "/srv/dev"}
      case "$PWD" in
        /srv/dev | /srv/dev/*) workdir="$PWD" ;;
      esac

      if [ "$#" -eq 0 ]; then
        set -- bash -l
      fi

      if [ -t 0 ] && [ -t 1 ]; then
        mode="--pty"
      else
        mode="--pipe"
      fi

      sudo_cmd=/run/wrappers/bin/sudo
      if [ "$(id -u)" -eq 0 ]; then sudo_cmd=""; fi

      # Exit code of the command is propagated by --wait.
      exec $sudo_cmd systemd-run --quiet --collect --slice=dev.slice \
        --uid=${cfg.user} --gid=${cfg.user} \
        -p OOMScoreAdjust=900 -p Nice=10 -p IOSchedulingClass=idle \
        --setenv=HOME=/srv/dev/home \
        --setenv=PATH=/run/wrappers/bin:/etc/profiles/per-user/${cfg.user}/bin:/run/current-system/sw/bin \
        --setenv=TERM="''${TERM:-dumb}" \
        --working-directory="$workdir" \
        "$mode" --wait -- "$@"
    '';
  };
in
{
  options.homelab.devenv = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Isolated developer environment (user, dataset, slice, devrun).";
    };
    memoryHigh = lib.mkOption {
      type = lib.types.str;
      default = "infinity";
      description = ''
        dev.slice MemoryHigh (throttling starts here). Off by default: throttling stalls every process in
        the slice, including the OpenCode server, which then stops answering its clients (2026-12-11: an
        agent's 10 GiB VM hung it for an hour). With only MemoryMax, the kernel OOM-kills the biggest
        process in the slice instead and the rest keeps running.
      '';
    };
    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = "7G";
      description = "dev.slice MemoryMax (hard limit, OOM inside the slice).";
    };
    cpuWeight = lib.mkOption {
      type = lib.types.int;
      default = 20;
      description = "dev.slice CPUWeight (default for other units is 100).";
    };
    ioWeight = lib.mkOption {
      type = lib.types.int;
      default = 20;
      description = "dev.slice IOWeight (default for other units is 100).";
    };
    quota = lib.mkOption {
      type = lib.types.str;
      default = "200G";
      description = "ZFS quota of rpool/dev.";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = "dev";
      description = "Account that runs dev work and OpenCode (no password, no SSH keys).";
    };
    passwordlessSudo = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Owner decision 2026-12-11: OpenCode (running as this user) gets passwordless sudo for
        server-wide work, not only inside /srv/dev. The slice limits still cap its own processes;
        root commands it runs through sudo are not sandboxed.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${cfg.user}.gid = 1100;
    users.users.${cfg.user} = {
      isNormalUser = true;
      uid = 1100;
      group = cfg.user;
      description = "Developer sandbox (devrun)";
      home = "/srv/dev/home";
      createHome = false; # homelab-dev-dataset.service creates it
      shell = pkgs.bashInteractive;
      # No password, no authorized keys: reachable only through `devrun` (sudo).
    };
    security.sudo.extraRules = lib.mkIf cfg.passwordlessSudo [{
      users = [ cfg.user ];
      commands = [{ command = "ALL"; options = [ "NOPASSWD" ]; }];
    }];
    # The owner's account can read dev files (setgid /srv/dev keeps the group).
    users.users.travis.extraGroups = [ cfg.user ];

    systemd.slices.dev = {
      description = "Developer sandbox (devrun)";
      sliceConfig = {
        MemoryHigh = cfg.memoryHigh;
        MemoryMax = cfg.memoryMax;
        MemorySwapMax = 0;
        CPUWeight = cfg.cpuWeight;
        IOWeight = cfg.ioWeight;
        TasksMax = 4096;
      };
    };

    # Never destroys or rolls back anything; only creates if missing and re-applies the quota.
    # rpool/dev is excluded from sanoid and syncoid (they list datasets explicitly).
    systemd.services.homelab-dev-dataset = {
      description = "Create the disposable dev dataset rpool/dev";
      after = [ "zfs-mount.service" ];
      wants = [ "zfs-mount.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        if ! ${zfs} list -H -o name rpool/dev >/dev/null 2>&1; then
          ${zfs} create -o mountpoint=/srv/dev -o compression=zstd -o atime=off \
            -o com.sun:auto-snapshot=false rpool/dev
        fi
        ${zfs} set quota=${cfg.quota} rpool/dev
        ${zfs} set com.sun:auto-snapshot=false rpool/dev
        if [ "$(${zfs} get -H -o value mounted rpool/dev)" != yes ]; then
          ${zfs} mount rpool/dev
        fi
        install -d -o ${cfg.user} -g ${cfg.user} -m 0750 /srv/dev/home
        # root-owned, group dev, setgid + sticky: dev can create projects but cannot remove
        # files it does not own (such as CLAUDE.md below).
        chown root:${cfg.user} /srv/dev
        chmod 3775 /srv/dev
        # Read-only, root-owned, replaced on every start (Claude-specific, see docs/devenv.md).
        install -m 0644 -o root -g root ${claudeRules} /srv/dev/CLAUDE.md
      '';
      path = [ pkgs.coreutils ];
    };

    # gh: GitHub CLI; dev's login lives in /srv/dev/home/.config/gh (docs/godmode.md).
    environment.systemPackages = [ devrun pkgs.gh ];
  };
}
