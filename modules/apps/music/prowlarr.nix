# Prowlarr (indexer manager) from nixpkgs, confined to the airvpn namespace like qBittorrent and slskd, so
# every indexer query leaves through the VPN. Owner request 2026-12-13 (docs/prowlarr.md).
#
# - Web UI/API 9696 inside the namespace, bound to the namespace address only. Reached from the host (and the
#   podman network) through the namespace portMapping, exactly like slskd's 5030; the LAN part of that DNAT is
#   dropped by the nft guard below. No Caddy vhost, no public hostname, no firewall port on the LAN.
# - Auth: Prowlarr's own Forms login, required for every address (Auth.Required=Enabled). The owner creates the
#   account on first visit through an SSH tunnel. The setup script uses the API key from config.xml instead.
# - State: StateDirectory /var/lib/prowlarr on rpool/var (a few MB; NO new ZFS dataset). Static user, not
#   DynamicUser, so the seed unit can chown a copied database.
# - Reaches qBittorrent on loopback inside the namespace, FlareSolverr on the namespace bridge address (host
#   side, port opened only on the bridge interface) and cellarr on its fixed podman address (lib.nix).
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.music.prowlarr;
  l = import ../lib.nix { inherit lib; };
  nsAddr = config.vpnNamespaces.airvpn.namespaceAddress;
  stateDir = "/var/lib/prowlarr";
in
{
  options.homelab.music.prowlarr = {
    enable = lib.mkEnableOption "Prowlarr inside the airvpn namespace";
    port = lib.mkOption { type = lib.types.port; default = 9696; };
    memoryMax = lib.mkOption { type = lib.types.str; default = "400M"; };
    seedDb = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Read-only path of an old Prowlarr SQLite database (from the old pool). prowlarr-seed copies it to
        ${stateDir}/prowlarr.db ONCE, only when none exists there yet; Prowlarr migrates the schema itself.
        Left null in the repo (the host sets it at deploy time).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.prowlarr = { isSystemUser = true; group = "prowlarr"; home = stateDir; };
    users.groups.prowlarr = { };

    services.prowlarr = {
      enable = true;
      # D-20261229-1: nixpkgs' prowlarr 3.2.x ships a global.json that pins a newer .NET SDK patch than nixpkgs has,
      # so `dotnet restore` fails and the whole system build (and the nightly update) with it. Drop the pin so the
      # SDK in nixpkgs is used. Only applied from 3.2 on; remove once nixpkgs builds prowlarr unmodified.
      package = pkgs.prowlarr.overrideAttrs (old: lib.optionalAttrs (lib.versionAtLeast old.version "3.2") {
        postPatch = (old.postPatch or "") + ''
          rm -f global.json
        '';
      });
      settings = {
        server = { inherit (cfg) port; bindaddress = nsAddr; };
        auth = { method = "Forms"; required = "Enabled"; };
      };
    };

    systemd.services.prowlarr = {
      vpnConfinement = {
        enable = true;
        vpnNamespace = "airvpn";
      };
      after = [ "prowlarr-seed.service" ];
      wants = [ "prowlarr-seed.service" ];
      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "prowlarr";
        Group = "prowlarr";
        StateDirectoryMode = "0700";
        MemoryMax = cfg.memoryMax;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
      };
    };

    # One-shot database seed from the old pool. Does nothing unless seedDb is set and no database exists yet.
    systemd.services.prowlarr-seed = lib.mkIf (cfg.seedDb != null) {
      description = "Seed Prowlarr from the old database (once)";
      before = [ "prowlarr.service" ];
      requiredBy = [ "prowlarr.service" ];
      # The old pool is imported and mounted by the migration unit.
      after = [ "music-migration-mounts.service" ];
      unitConfig.ConditionPathExists = "!${stateDir}/prowlarr.db";
      serviceConfig = {
        Type = "oneshot";
        Environment = "PATH=${lib.makeBinPath [ pkgs.coreutils ]}";
        RemainAfterExit = true;
        ExecStart = pkgs.writeShellScript "prowlarr-seed" ''
          set -eu
          install -d -m 0700 -o prowlarr -g prowlarr ${stateDir}
          install -m 0600 -o prowlarr -g prowlarr ${lib.escapeShellArg (toString cfg.seedDb)} ${stateDir}/prowlarr.db
          echo "prowlarr-seed: copied the old database (schema migrated by Prowlarr on start)"
        '';
      };
    };

    # Same exposure as slskd's 5030: host and podman network via DNAT to the namespace, LAN dropped.
    vpnNamespaces.airvpn.portMappings = [ { from = cfg.port; to = cfg.port; } ];
    networking.nftables.tables.vpn-ui-guard-prowlarr = {
      family = "inet";
      content = ''
        chain forward {
          type filter hook forward priority filter - 1; policy accept;
          ip daddr ${nsAddr} tcp dport ${toString cfg.port} ip saddr != ${l.subnet} drop
          ip6 daddr fd93:9701:1d00::2 tcp dport ${toString cfg.port} drop
        }
      '';
    };

    # FlareSolverr listens on the host (8191, allowed only from podman bridges); let the namespace's host-side
    # bridge interface reach it too. Internal veth only, not a LAN interface.
    networking.firewall.interfaces."airvpn-br".allowedTCPPorts = [ 8191 ];
  };
}
