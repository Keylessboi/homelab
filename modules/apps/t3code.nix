# T3 Code (github.com/pingdotgg/t3code): web GUI for coding agents (Claude Code, OpenCode, Antigravity).
# Runs as `dev` in dev.slice on loopback; tailnet only through `tailscale serve`. Details: docs/t3code.md.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.t3code;
  dev = config.homelab.devenv.user;
  home = "/srv/dev/home";
  tailscale = "${config.services.tailscale.package}/bin/tailscale";

  # Self-contained prebuilt executable: patching or stripping would corrupt it, nix-ld loads it.
  package = pkgs.stdenvNoCC.mkDerivation (final: {
    pname = "t3code-server";
    version = "0.1.18";
    src = pkgs.fetchurl {
      url = "https://github.com/pingdotgg/t3code/releases/download/v${final.version}/t3-${final.version}-linux-x64.tar.gz";
      sha256 = "f0e117ca1fd9319a6161db432f99db7f51ef26d59e1efdb5dd3001eab97f75b2";
    };
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      mkdir -p $out/lib/t3 $out/bin
      cp -r . $out/lib/t3/
      ln -s $out/lib/t3/t3 $out/bin/t3
    '';
  });

  # Antigravity CLI: T3 Code uses an `agy` on PATH, so only the Google sign-in is left for the owner.
  agy = pkgs.stdenvNoCC.mkDerivation {
    pname = "antigravity-cli-bin";
    version = "1.6.6";
    src = pkgs.fetchurl {
      url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.6-5246849309868032/linux-x64/cli_linux_x64.tar.gz";
      sha512 = "c094bc26f28e5fe1808ad9dc68362cb1e3d3baa02ddbc7431da85aee76a240887556cb34f412810cc953851b32e5cb9667013795d574b1bcfbb637c89f49c96a";
    };
    sourceRoot = ".";
    dontFixup = true;
    installPhase = "install -Dm755 antigravity $out/bin/agy";
  };

  path = lib.concatStringsSep ":" [
    "${home}/.local/bin" # opencode -> LarpCode (larpcode.nix)
    "${agy}/bin"
    (lib.makeBinPath (with pkgs; [ nodejs_24 git gh bubblewrap coreutils findutils gnugrep gnused gawk diffutils bash curl ]))
    "/run/wrappers/bin"
    "/run/current-system/sw/bin" # claude
  ];

  # OpenCode and Antigravity are off in a fresh T3 install: switch them on once, keep the owner's later choice.
  seed = pkgs.writeShellScript "t3code-seed" ''
    set -euo pipefail
    dir=${home}/.t3/userdata
    f=$dir/settings.json
    mkdir -p "$dir"
    [ -s "$f" ] || echo '{}' > "$f"
    tmp=$(${pkgs.coreutils}/bin/mktemp "$f.XXXXXX")
    ${pkgs.jq}/bin/jq 'reduce ("opencode", "antigravity") as $d (.; .providerInstances[$d] //= {driver: $d, enabled: true})' "$f" > "$tmp"
    ${pkgs.coreutils}/bin/mv "$tmp" "$f"
  '';

  # `t3` as the service's user and data directory (sign-ins, session list).
  asDev = pkgs.writeShellScriptBin "homelab-t3" ''
    exec /run/current-system/sw/bin/devrun ${package}/bin/t3 "$@"
  '';

  # One-time link for a new browser or phone, with the tailnet address filled in.
  pair = pkgs.writeShellScriptBin "homelab-t3-pair" ''
    set -euo pipefail
    host=$(${tailscale} status --json | ${pkgs.jq}/bin/jq -r '.Self.DNSName | rtrimstr(".")')
    out=$(${asDev}/bin/homelab-t3 auth pairing create --base-url "https://$host:${toString cfg.tailnetPort}" "$@")
    printf '%s\n' "$out"
  '';
in
{
  options.homelab.t3code = {
    enable = lib.mkEnableOption "T3 Code server for coding agents" // { default = true; };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3773;
      description = "Loopback port of the T3 Code server.";
    };
    tailnetPort = lib.mkOption {
      type = lib.types.port;
      default = 8773;
      description = "HTTPS port offered to the tailnet by `tailscale serve`.";
    };
    allowSudo = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Let agents started from T3 Code use the dev user's passwordless sudo. Off: the unit sets
        NoNewPrivileges, so they stay inside the dev environment (owner's call to change).
      '';
    };
  };

  config = lib.mkIf (cfg.enable && config.homelab.devenv.enable) {
    programs.nix-ld.enable = true;
    environment.systemPackages = [ asDev pair ];

    systemd.services.t3code = {
      description = "T3 Code server (loopback)";
      wantedBy = [ "multi-user.target" ];
      after = [ "homelab-dev-dataset.service" "network-online.target" ];
      requires = [ "homelab-dev-dataset.service" ];
      wants = [ "network-online.target" ];
      environment = {
        HOME = home;
        PATH = lib.mkForce path;
        T3CODE_HOME = "${home}/.t3";
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      };
      serviceConfig = {
        User = dev;
        Group = dev;
        Slice = "dev.slice";
        OOMScoreAdjust = 900;
        OOMPolicy = "continue";
        Nice = 10;
        IOSchedulingClass = "idle";
        NoNewPrivileges = !cfg.allowSudo;
        WorkingDirectory = "/srv/dev";
        ExecStartPre = seed;
        ExecStart = "${package}/bin/t3 serve --no-browser --host 127.0.0.1 --port ${toString cfg.port}";
        # `serve` prints pairing secrets; keep them out of the journal.
        StandardOutput = "null";
        Restart = "always";
        RestartSec = 10;
        KillMode = "mixed";
        TimeoutStopSec = 30;
      };
    };

    homelab.gaming.deprioritizeServices = [ "t3code" ];

    # Tailnet only (WireGuard) plus T3's own pairing; no firewall port is opened.
    systemd.services.t3code-tailnet = {
      description = "Offer T3 Code to the tailnet";
      wantedBy = [ "multi-user.target" ];
      after = [ "tailscaled.service" ];
      wants = [ "tailscaled.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # The backend may not be up when the unit starts at boot (D-20261223-2).
        ExecStartPre = pkgs.writeShellScript "t3code-tailnet-wait" ''
          for _ in $(${pkgs.coreutils}/bin/seq 90); do
            state=$(${tailscale} status --json 2>/dev/null | ${pkgs.jq}/bin/jq -r '.BackendState // "NoState"' || echo NoState)
            [ "$state" = Running ] && exit 0
            ${pkgs.coreutils}/bin/sleep 1
          done
          echo "tailscaled backend not Running after 90 s" >&2
          exit 1
        '';
        TimeoutStartSec = 150;
        ExecStart = "${tailscale} serve --bg --https=${toString cfg.tailnetPort} http://127.0.0.1:${toString cfg.port}";
        ExecStop = "${tailscale} serve --https=${toString cfg.tailnetPort} off";
      };
    };
  };
}
