# God Mode (github.com/Keylessboi/snifffle), a budget-aware coding-agent harness, and the OpenCode
# server it plugs into, run in the dev environment (user `dev`, dev.slice, /srv/dev) and reachable
# on the tailnet only, under its own node name. Details and one-time steps: docs/godmode.md.
#   godmode-setup      installs the pinned OpenCode release, clones or fast-forwards the harness,
#                      links its plugin into dev's OpenCode config (oneshot, re-run at each start)
#   godmode-opencode   `opencode serve --service` on 127.0.0.1 (the background server clients use)
#   tailscaled-godmode optional (cfg.tailnet, off): a second, userspace tailscaled named cfg.hostname
#   godmode-serve      optional (cfg.tailnet, off): Tailscale Serve -> the OpenCode server
# Clients normally reach the server through OpenCode's own remote access (`opencode pair --remote`).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.godmode;
  dev = config.homelab.devenv.user;
  home = "/srv/dev/home";
  prefix = "${home}/.local"; # npm global prefix: ${prefix}/bin/opencode
  tsSocket = "/run/tailscale-godmode/tailscaled.sock";
  ts = "${pkgs.tailscale}/bin/tailscale --socket=${tsSocket}";

  # What the harness and its sandboxed agents need on PATH (bubblewrap + pasta: docs/security.md
  # of the harness). /run/wrappers/bin is listed for completeness; setuid does nothing under
  # the harness's no_new_privs sandbox.
  path = lib.concatStringsSep ":" [
    "${prefix}/bin"
    (lib.makeBinPath (
      with pkgs;
      [
        nodejs_24
        git
        bubblewrap
        passt
        coreutils
        findutils
        gnugrep
        gnused
        gawk
        diffutils
        bash
        curl
        gh
        cacert
      ]
    ))
    "/run/wrappers/bin"
    "/run/current-system/sw/bin"
  ];

  environment = {
    HOME = home;
    PATH = lib.mkForce path;
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    # The release is pinned here (cfg.opencodeVersion); the harness's own updater checks a
    # release before it switches, so OpenCode's silent self-update stays off.
    OPENCODE_DISABLE_AUTOUPDATE = "1";
  };

  # Same treatment as `devrun`: the kernel picks dev work first under memory pressure.
  sandboxed = {
    User = dev;
    Group = dev;
    Slice = "dev.slice";
    OOMScoreAdjust = 900;
    Nice = 10;
    IOSchedulingClass = "idle";
  };

  setup = pkgs.writeShellScript "godmode-setup" ''
    set -euo pipefail
    want=${lib.escapeShellArg cfg.opencodeVersion}
    have=$(${prefix}/bin/opencode --version 2>/dev/null || true)
    if [ "$have" != "opencode v$want" ]; then
      echo "installing OpenCode $want (had: ''${have:-none})"
      mkdir -p ${prefix}
      npm install --global --prefix ${prefix} --no-fund --no-audit "@opencode/cli@$want"
    fi

    dir=${lib.escapeShellArg cfg.directory}
    if [ ! -d "$dir/.git" ]; then
      git clone --quiet ${lib.escapeShellArg cfg.repo} "$dir"
    elif [ -z "$(git -C "$dir" status --porcelain)" ]; then
      # Never overwrite local work: a dirty or diverged clone is left as it is.
      git -C "$dir" pull --quiet --ff-only || echo "harness clone not fast-forwardable; left as is" >&2
    else
      echo "harness clone has local changes; not updating it" >&2
    fi

    # Links the plugin, agents and skills into ~/.config/opencode (idempotent).
    node "$dir/src/cli.ts" install
    # Every session loads the homelab policy (/srv/dev/AGENTS.md, root-owned, devenv.nix) whatever its
    # working directory; re-added on each start if it was removed. Other keys are left as they are.
    cfgjson="$HOME/.config/opencode/opencode.json"
    [ -s "$cfgjson" ] || echo '{"$schema": "https://opencode.ai/config.json"}' > "$cfgjson"
    tmp=$(mktemp "$cfgjson.XXXXXX")
    if ${pkgs.jq}/bin/jq '.instructions = (((.instructions // []) - ["/srv/dev/AGENTS.md"]) + ["/srv/dev/AGENTS.md"])' \
        "$cfgjson" > "$tmp"; then
      mv "$tmp" "$cfgjson"
    else
      rm -f "$tmp"; echo "opencode.json is not valid JSON; homelab policy not added to instructions" >&2
    fi
    # The background server listens on loopback only; Tailscale Serve is the way in.
    ${prefix}/bin/opencode service set hostname 127.0.0.1
    ${prefix}/bin/opencode service set port ${toString cfg.port}
  '';

  serve = pkgs.writeShellScript "godmode-serve" ''
    set -euo pipefail
    state=$(${ts} status --json 2>/dev/null | ${pkgs.jq}/bin/jq -r '.BackendState // "NoState"' || echo NoState)
    if [ "$state" != "Running" ]; then
      echo "node ${cfg.hostname} is not logged in yet ($state); see docs/godmode.md, step 1"
      exit 0
    fi
    ${ts} serve --bg --https=443 http://127.0.0.1:${toString cfg.port} >/dev/null
    ${ts} serve --bg --tcp=${toString cfg.port} tcp://127.0.0.1:${toString cfg.port} >/dev/null
  '';
in
{
  options.homelab.godmode = {
    enable = lib.mkEnableOption "God Mode coding-agent harness and its OpenCode server" // {
      default = true;
    };
    repo = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/Keylessboi/snifffle.git";
      description = "Harness repository (public, cloned read-only over HTTPS).";
    };
    directory = lib.mkOption {
      type = lib.types.str;
      default = "/srv/dev/godmode";
      description = "Clone of the harness, owned by the dev user.";
    };
    opencodeVersion = lib.mkOption {
      type = lib.types.str;
      default = "2.4.3";
      description = "OpenCode release (npm @opencode/cli) the harness is tested against.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 49374;
      description = "Loopback port of the OpenCode background server (also served as TCP on the tailnet node).";
    };
    tailnet = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Also serve the OpenCode server on the tailnet as its own node (cfg.hostname).";
    };
    hostname = lib.mkOption {
      type = lib.types.str;
      default = "godmode-dev";
      description = "Tailnet node name of the OpenCode server (MagicDNS: <hostname>.<tailnet>.ts.net).";
    };
  };

  config = lib.mkIf (cfg.enable && config.homelab.devenv.enable) (lib.mkMerge [ {
    # The npm build of OpenCode is a prebuilt glibc binary; nix-ld provides the loader it expects.
    programs.nix-ld.enable = true;

    systemd.services.godmode-setup = {
      description = "God Mode: install OpenCode, update the harness, link its plugin";
      after = [
        "homelab-dev-dataset.service"
        "network-online.target"
      ];
      requires = [ "homelab-dev-dataset.service" ];
      wants = [ "network-online.target" ];
      inherit environment;
      serviceConfig = sandboxed // {
        Type = "oneshot";
        RemainAfterExit = true;
        WorkingDirectory = "/srv/dev";
        TimeoutStartSec = "15min";
        ExecStart = setup;
      };
    };

    systemd.services.godmode-opencode = {
      description = "God Mode: OpenCode background server (loopback)";
      # A deploy must not kill running agent sessions; new unit settings (OOMPolicy) apply at the
      # daemon-reload, an OpenCode upgrade still restarts it through godmode-setup (Requires=).
      restartIfChanged = false;
      wantedBy = [ "multi-user.target" ];
      after = [ "godmode-setup.service" ];
      requires = [ "godmode-setup.service" ];
      inherit environment;
      serviceConfig = sandboxed // {
        WorkingDirectory = "/srv/dev";
        ExecStart = "${prefix}/bin/opencode serve --service";
        Restart = "always";
        RestartSec = 10;
        # Agent sessions and their sandboxes are children; stop them with the server.
        KillMode = "mixed";
        TimeoutStopSec = 30;
        # An agent's runaway job (a VM, a big build) that hits dev.slice's MemoryMax is OOM-killed by
        # the kernel; the server itself must keep running (systemd's default would stop the whole unit).
        OOMPolicy = "continue";
      };
    };

    # While a game stream runs the server stays reachable but gets the lowest CPU/IO weight, so agent
    # runs yield to the game instead of being frozen (owner decision 2026-12-11).
    homelab.gaming.deprioritizeServices = [ "godmode-opencode" ];
  }
  (lib.mkIf cfg.tailnet {
      # A second tailscaled in userspace mode: its own node (cfg.hostname) with its own state, so the
      # server's main node keeps its name, ACLs and routes. No TUN device, no firewall change.
      systemd.services.tailscaled-godmode = {
        description = "Tailscale node ${cfg.hostname} (userspace) for the God Mode OpenCode server";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.tailscale}/bin/tailscaled --tun=userspace-networking --port=0 --statedir=/var/lib/tailscale-godmode --socket=${tsSocket}";
          StateDirectory = "tailscale-godmode";
          StateDirectoryMode = "0700";
          RuntimeDirectory = "tailscale-godmode";
          Restart = "on-failure";
        };
      };

      # Re-applied every few minutes, so serving starts by itself once the node is logged in.
      systemd.services.godmode-serve = {
        description = "Tailscale Serve: ${cfg.hostname} -> OpenCode on 127.0.0.1:${toString cfg.port}";
        after = [ "tailscaled-godmode.service" ];
        requires = [ "tailscaled-godmode.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = serve;
        };
      };
      systemd.timers.godmode-serve = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = "5min";
        };
      };
  })
  ]);
}
