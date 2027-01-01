# LarpCode (github.com/Tazmyan/LarpCode), a fork of OpenCode, runs in the dev environment (user `dev`,
# dev.slice, /srv/dev). It replaces stock OpenCode and the God Mode (snifffle) harness. `opencode` on the
# dev PATH is a link to it, which is how T3 Code finds it. Details and one-time steps: docs/larpcode.md.
#   larpcode-setup     links the pinned binary into dev's ~/.local/bin (oneshot, re-run at each start)
#   larpcode-local-config  installs the server-local content guidelines and disables Auto JB
#   larpcode           `larpcode serve --service` on 127.0.0.1 (the background server clients use)
#   tailscaled-larpcode, larpcode-serve   optional (cfg.tailnet, off): Tailscale Serve -> the server
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.larpcode;
  dev = config.homelab.devenv.user;
  home = "/srv/dev/home";
  prefix = "${home}/.local";

  # The content guidelines stay server-local; this tracked symlink only points at the file in dev's
  # data directory, so no guideline text is committed or pushed. CI sees a dangling link and the
  # unit leaves AGENTS.md alone there.
  guidelinesFile = ../../hosts/awesomemediaserver/larpcode-guidelines.md;

  # Self-contained prebuilt executable: patching or stripping would corrupt it, nix-ld loads it.
  package = pkgs.stdenvNoCC.mkDerivation (final: {
    pname = "larpcode-cli";
    version = "1.1.2-egress.2";
    src = pkgs.fetchurl {
      url = "https://github.com/Keylessboi/LarpCode/releases/download/v${final.version}/larpcode-linux-x64";
      sha256 = "adb548935fd57f2bb8527d817186328af31564cd5ca3dc7381ad082547a3f8d3";
    };
    dontUnpack = true;
    dontFixup = true;
    installPhase = "install -Dm755 $src $out/bin/larpcode";
  });
  tsSocket = "/run/tailscale-larpcode/tailscaled.sock";
  ts = "${pkgs.tailscale}/bin/tailscale --socket=${tsSocket}";

  # T3 Code takes `opencode --version` for the OpenCode release and refuses anything below 2.0.18, while
  # LarpCode prints its own numbering. Answer with the upstream version it is built on (packages/cli in
  # LarpCode's source; check it on a major LarpCode update), pass everything else through.
  opencodeCompat = pkgs.writeShellScript "opencode" ''
    if [ "$#" -eq 1 ] && [ "$1" = --version ]; then
      echo 2.3.0
      exit 0
    fi
    exec ${package}/bin/larpcode "$@"
  '';

  # What the agents need on PATH.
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
        wireproxy
        unzip
      ]
    ))
    "/run/wrappers/bin"
    "/run/current-system/sw/bin"
  ];

  environment = {
    HOME = home;
    PATH = lib.mkForce path;
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    # The release is pinned above; a self-update could not replace the store path anyway.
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

  setup = pkgs.writeShellScript "larpcode-setup" ''
    set -euo pipefail
    mkdir -p ${prefix}/bin "$HOME/.config/opencode"
    # The npm install of stock OpenCode that LarpCode replaces.
    rm -rf ${prefix}/lib/node_modules/@opencode
    ln -sfn ${package}/bin/larpcode ${prefix}/bin/larpcode
    for name in opencode opencode2; do
      ln -sfn ${opencodeCompat} ${prefix}/bin/$name
    done

    # Every session loads the homelab policy (/srv/dev/AGENTS.md, root-owned, devenv.nix) whatever its
    # working directory. Entries of the removed harness are dropped; other keys are left as they are.
    cfgjson="$HOME/.config/opencode/opencode.json"
    [ -s "$cfgjson" ] || echo '{"$schema": "https://opencode.ai/config.json"}' > "$cfgjson"
    tmp=$(mktemp "$cfgjson.XXXXXX")
    if ${pkgs.jq}/bin/jq '.instructions = ([(.instructions // [])[] | select(. != "/srv/dev/AGENTS.md" and (startswith("/srv/dev/godmode/") | not))] + ["/srv/dev/AGENTS.md"])' \
        "$cfgjson" > "$tmp"; then
      mv "$tmp" "$cfgjson"
    else
      rm -f "$tmp"; echo "opencode.json is not valid JSON; homelab policy not added to instructions" >&2
    fi
    # LarpCode guards (modules/apps/larpcode-plugins): WARP re-setup after a watchdog teardown, and the
    # Kilo Free fallback on a free-pool refusal. Copied on every start; the pair stays side by side.
    install -d "$HOME/.config/opencode/plugins" "$HOME/.config/opencode/plugin-lib"
    install -m 0644 ${./larpcode-plugins/plugins/larpcode-warp-guard.ts} "$HOME/.config/opencode/plugins/larpcode-warp-guard.ts"
    install -m 0644 ${./larpcode-plugins/plugins/larpcode-kilo-fallback.ts} "$HOME/.config/opencode/plugins/larpcode-kilo-fallback.ts"
    install -m 0644 ${./larpcode-plugins/plugin-lib/warp-guard-core.ts} "$HOME/.config/opencode/plugin-lib/warp-guard-core.ts"
    install -m 0644 ${./larpcode-plugins/plugin-lib/kilo-fallback-core.ts} "$HOME/.config/opencode/plugin-lib/kilo-fallback-core.ts"
    # The background server listens on loopback only.
    ${prefix}/bin/larpcode service set hostname 127.0.0.1
    ${prefix}/bin/larpcode service set port ${toString cfg.port}
  '';

  # Kept separate from larpcode-setup so changing it does not restart the running server. Auto JB
  # replaces the workspace AGENTS.md with its bundled profile, so keep it off; the rest of the
  # owner's Auto JB state is preserved.
  localConfig = pkgs.writeShellScript "larpcode-local-config" ''
    set -euo pipefail
    src=${guidelinesFile}
    if [ -f "$src" ]; then
      install -D -m 0644 "$src" "$HOME/.config/opencode/AGENTS.md"
    else
      echo "larpcode-local-config: content guidelines source missing; leaving AGENTS.md alone" >&2
    fi
    abliterated="$HOME/.local/share/opencode/larpcode-abliterated.json"
    mkdir -p "$(dirname "$abliterated")"
    if [ -s "$abliterated" ] && ${pkgs.jq}/bin/jq -e . "$abliterated" >/dev/null 2>&1; then
      tmp=$(mktemp "$abliterated.XXXXXX")
      if ${pkgs.jq}/bin/jq '.enabled = false | .autoJbFreeModels = false' "$abliterated" > "$tmp"; then
        mv "$tmp" "$abliterated"
      else
        rm -f "$tmp"
        exit 1
      fi
    else
      printf '%s\n' '{"enabled":false,"profile":"auto","autoJbFreeModels":false}' > "$abliterated"
    fi
  '';

  serve = pkgs.writeShellScript "larpcode-serve" ''
    set -euo pipefail
    state=$(${ts} status --json 2>/dev/null | ${pkgs.jq}/bin/jq -r '.BackendState // "NoState"' || echo NoState)
    if [ "$state" != "Running" ]; then
      echo "node ${cfg.hostname} is not logged in yet ($state); see docs/larpcode.md"
      exit 0
    fi
    ${ts} serve --bg --https=443 http://127.0.0.1:${toString cfg.port} >/dev/null
    ${ts} serve --bg --tcp=${toString cfg.port} tcp://127.0.0.1:${toString cfg.port} >/dev/null
  '';
in
{
  options.homelab.larpcode = {
    enable = lib.mkEnableOption "LarpCode coding agent and its background server" // {
      default = true;
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 49374;
      description = "Loopback port of the LarpCode background server (also served as TCP on the tailnet node).";
    };
    tailnet = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Also serve the LarpCode server on the tailnet as its own node (cfg.hostname).";
    };
    hostname = lib.mkOption {
      type = lib.types.str;
      default = "larpcode-dev";
      description = "Tailnet node name of the LarpCode server (MagicDNS: <hostname>.<tailnet>.ts.net).";
    };
  };

  config = lib.mkIf (cfg.enable && config.homelab.devenv.enable) (lib.mkMerge [ {
    # LarpCode is a prebuilt glibc binary; nix-ld provides the loader it expects.
    programs.nix-ld.enable = true;

    systemd.services.larpcode-setup = {
      description = "LarpCode: link the pinned release and set its config";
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

    systemd.services.larpcode-local-config = {
      description = "LarpCode: install local content guidelines and disable Auto JB";
      wantedBy = [ "multi-user.target" ];
      after = [ "homelab-dev-dataset.service" ];
      before = [ "larpcode.service" ];
      requires = [ "homelab-dev-dataset.service" ];
      inherit environment;
      serviceConfig = sandboxed // {
        Type = "oneshot";
        RemainAfterExit = true;
        WorkingDirectory = "/srv/dev";
        ExecStart = localConfig;
      };
    };

    systemd.services.larpcode = {
      description = "LarpCode background server (loopback)";
      # A deploy must not kill running agent sessions; new unit settings (OOMPolicy) apply at the
      # daemon-reload, a LarpCode upgrade still restarts it through larpcode-setup (Requires=).
      restartIfChanged = false;
      wantedBy = [ "multi-user.target" ];
      after = [ "larpcode-setup.service" ];
      requires = [ "larpcode-setup.service" ];
      inherit environment;
      serviceConfig = sandboxed // {
        WorkingDirectory = "/srv/dev";
        ExecStart = "${prefix}/bin/larpcode serve --service";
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
    homelab.gaming.deprioritizeServices = [ "larpcode" ];
  }
  (lib.mkIf cfg.tailnet {
      # A second tailscaled in userspace mode: its own node (cfg.hostname) with its own state, so the
      # server's main node keeps its name, ACLs and routes. No TUN device, no firewall change.
      systemd.services.tailscaled-larpcode = {
        description = "Tailscale node ${cfg.hostname} (userspace) for the God Mode OpenCode server";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.tailscale}/bin/tailscaled --tun=userspace-networking --port=0 --statedir=/var/lib/tailscale-larpcode --socket=${tsSocket}";
          StateDirectory = "tailscale-larpcode";
          StateDirectoryMode = "0700";
          RuntimeDirectory = "tailscale-larpcode";
          Restart = "on-failure";
        };
      };

      # Re-applied every few minutes, so serving starts by itself once the node is logged in.
      systemd.services.larpcode-serve = {
        description = "Tailscale Serve: ${cfg.hostname} -> LarpCode on 127.0.0.1:${toString cfg.port}";
        after = [ "tailscaled-larpcode.service" ];
        requires = [ "tailscaled-larpcode.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = serve;
        };
      };
      systemd.timers.larpcode-serve = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = "5min";
        };
      };
  })
  ]);
}
