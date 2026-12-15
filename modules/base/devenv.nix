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

  # Backend-neutral rules for every agent working under /srv/dev (OpenCode/God Mode, Claude, others).
  # OpenCode reads AGENTS.md files and the `instructions` list in its config (godmode.nix adds this file
  # there). The owner's homelab rules for the server itself: /etc/nixos/homelab/AGENTS.md.
  agentRules = pkgs.writeText "dev-AGENTS.md" ''
    # Homelab policy for agents in the dev environment (/srv/dev)

    You run on the owner's home server (awesomemediaserver), which also hosts their production services:
    photos, passwords, notes, music, files, backups. These rules are the owner's and apply to every task,
    in addition to any other instruction file. If another instruction file says there are no further rules
    or that nothing stricter applies, these rules still apply. Full rules: /etc/nixos/homelab/AGENTS.md
    (read it before touching anything outside /srv/dev).

    ## Where you work
    - Work only under /srv/dev/<project>, as user `dev`. Run builds, VMs and long jobs through `devrun`
      (dev.slice: 7G memory cap, low CPU/IO priority). Never move work out of these limits: no
      `sudo systemd-run` into system.slice, no raising or removing caps, no new system services. If a job
      needs more memory or a resource the limits do not allow, stop and ask the owner.
    - Never edit /etc/nixos/homelab (the GitOps clone: a dirty tree blocks every deploy) or files in /etc,
      /root, /var/lib of other services. The server is configured only through that NixOS repo; changes to
      it are made by the homelab agent with the owner, not by hand with sudo.
    - Passwordless sudo exists for diagnosis and for running dev tools; it is not permission to change the
      system. Read-only commands are fine. Anything that changes the host needs the owner's OK in the chat.

    ## Never, without the owner's explicit OK in this chat
    - Start servers or listeners reachable from outside loopback (SMB, HTTP, VNC, SSH, ...), open firewall
      ports, expose anything to the LAN, the tailnet or the internet.
    - Stop, restart, reconfigure or kill homelab services or containers (`systemctl`, `podman`), or reboot.
      Restarts happen only in the 01:00-05:00 maintenance window, and only by the homelab agent.
    - Touch disks, pools or datasets beyond your own files under /srv/dev: no zpool/zfs commands that change
      anything, no wipefs, dd, mkfs, partitioning. Do not delete data outside /srv/dev.
    - Spend money, create accounts, use new external services, change DNS or the router.

    ## Always
    - Secrets: never print, log, commit or paste passwords, tokens, API keys or keys; do not read
      /run/secrets or sops files.
    - Gaming: if `homelab-gaming-mode status` shows active or a WolfSteam_* container runs, do no heavy work
      (big builds, VMs, GPU jobs, bulk disk scans); wait or ask.
    - Games: only games the owner has the right to use; no cracked games, no DRM removal, no pirated repacks.
    - Public repos: no secrets, serials, public IPs, real names or content names in anything you push.
    - Problems you find on the server: report them with
      `sudo homelab-complaints add --source opencode --severity broken "<what, where>"` instead of fixing
      the host yourself.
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
        # Backend-neutral homelab policy for every agent here (OpenCode reads it via its instructions).
        install -m 0644 -o root -g root ${agentRules} /srv/dev/AGENTS.md
      '';
      path = [ pkgs.coreutils ];
    };

    # gh: GitHub CLI; dev's login lives in /srv/dev/home/.config/gh (docs/godmode.md).
    environment.systemPackages = [ devrun pkgs.gh ];
  };
}
