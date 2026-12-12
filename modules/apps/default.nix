# Application modules for awesomemediaserver. Imported by hosts/awesomemediaserver.
# Assumes modules/base provides: users `media` (uid 1000, gid 1001), secrets.nix (sops-nix),
# Caddy (services.caddy.enable) and the VPN-Confinement NixOS module
# (vpnNamespaces / vpnConfinement). The podman oci-containers backend is enabled here.
{ config, lib, ... }:
let
  cfg = config.homelab.apps;
in
{
  imports = [
    ./net.nix
    ./postgres.nix
    ./immich.nix
    ./vaultwarden.nix
    ./notesnook.nix
    ./authentik.nix
    ./files.nix
    ./security.nix
    ./dashboard.nix
    ./gaming.nix
    ./godmode.nix
    ./music/vpn.nix
    ./music/qbittorrent.nix
    ./music/slskd.nix
    ./music/slskr.nix
    ./music/cellarr.nix
    ./music/octo.nix
    ./music/qui.nix
    ./music/reapers.nix
    ./music/navidrome.nix
    ./music/beets.nix
    ./music/flaresolverr.nix
    ./music/custom-containers.nix
    ./music/retention.nix
    ./music/opus.nix
    ./music/migration.nix
  ];

  options.homelab.apps = {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "sandstorm.chat";
      description = ''
        Public DNS suffix of every app. Hostnames are kept from the previous cluster
        (immich.<domain>, vaultwarden.<domain>, authentik.<domain>, lidarr.<domain>,
        navidrome.<domain>, octo.<domain>, qui.<domain>, notesnook-*.<domain>) plus
        the new files.<domain>.
      '';
    };
    acmeEmail = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Contact address for the public ACME (Let's Encrypt) account used by Caddy.";
    };
  };

  config = {
    virtualisation.podman.enable = true;
    virtualisation.oci-containers.backend = lib.mkDefault "podman";

    # Public certificates through Caddy's automatic ACME (HTTP-01/TLS-ALPN on 80/443).
    services.caddy.email = lib.mkIf (cfg.acmeEmail != null) cfg.acmeEmail;
  };
}
