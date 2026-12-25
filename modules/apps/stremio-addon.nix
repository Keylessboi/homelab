# Stremio add-on for openly licensed media (docs/stremio-addon.md). The code and its node_modules live in the
# dev dataset; this module only runs it, on loopback, and offers it to the tailnet over HTTPS.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.stremioAddon;
  tailscale = lib.getExe config.services.tailscale.package;
in
{
  options.homelab.stremioAddon = {
    enable = lib.mkEnableOption "the self-hosted Stremio add-on" // {
      default = true;
    };
    directory = lib.mkOption {
      type = lib.types.str;
      default = "/srv/dev/stremio-addon";
      description = "Checkout of the add-on with node_modules installed.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 7010;
      description = "Loopback port of the add-on.";
    };
    httpsPort = lib.mkOption {
      type = lib.types.port;
      default = 7443;
      description = "Tailnet HTTPS port (443 belongs to Caddy).";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.stremio-addon = {
      description = "Stremio add-on (loopback)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
        "homelab-dev-dataset.service"
      ];
      environment = {
        HOST = "127.0.0.1";
        PORT = toString cfg.port;
        SOURCES_FILE = "${cfg.directory}/config/sources.json";
        CACHE_DIR = "/var/cache/stremio-addon";
      };
      serviceConfig = {
        # Not the `dev` user: it has passwordless sudo, and this process parses data from the internet.
        DynamicUser = true;
        CacheDirectory = "stremio-addon";
        WorkingDirectory = cfg.directory;
        ExecStart = "${lib.getExe pkgs.nodejs_24} src/server.js";
        Restart = "on-failure";
        RestartSec = 10;
        Slice = "dev.slice";
        MemoryMax = "512M";
        ProtectHome = true;
        PrivateDevices = true;
      };
    };

    # Tailnet only; no firewall port is opened.
    systemd.services.stremio-addon-tailnet = {
      description = "Offer the Stremio add-on to the tailnet";
      wantedBy = [ "multi-user.target" ];
      after = [
        "tailscaled.service"
        "stremio-addon.service"
      ];
      wants = [ "tailscaled.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # `tailscale serve` fails until the backend is Running (D-20261223-2).
        ExecStartPre = pkgs.writeShellScript "stremio-addon-tailnet-wait" ''
          for _ in $(seq 90); do
            state=$(${tailscale} status --json 2>/dev/null | ${pkgs.jq}/bin/jq -r '.BackendState // "NoState"' || echo NoState)
            [ "$state" = Running ] && exit 0
            sleep 1
          done
          echo "tailscaled backend not Running after 90 s (state: $state)" >&2
          exit 1
        '';
        TimeoutStartSec = 150;
        ExecStart = "${tailscale} serve --bg --https=${toString cfg.httpsPort} http://127.0.0.1:${toString cfg.port}";
        ExecStop = "${tailscale} serve --https=${toString cfg.httpsPort} off";
      };
    };
  };
}
