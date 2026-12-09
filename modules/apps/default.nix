# Application modules for awesomemediaserver. Imported by hosts/awesomemediaserver.
# Assumes modules/base provides: users `media` (uid 1000, gid 1001), sops-nix,
# podman + virtualisation.oci-containers backend, Caddy (services.caddy.enable),
# and the VPN-Confinement NixOS module (vpnNamespaces / vpnConfinement).
{ lib, ... }:
{
  imports = [
    ./postgres.nix
    ./immich.nix
    ./vaultwarden.nix
    ./notesnook.nix
    ./authentik.nix
    ./files.nix
    ./music/vpn.nix
    ./music/qbittorrent.nix
    ./music/slskd.nix
    ./music/lidarr.nix
    ./music/navidrome.nix
    ./music/beets.nix
    ./music/flaresolverr.nix
    ./music/custom-containers.nix
    ./music/retention.nix
  ];

  options.homelab.apps.domain = lib.mkOption {
    type = lib.types.str;
    default = "home.arpa";
    description = ''
      Internal DNS suffix used for the Caddy virtual hosts of every app
      (immich.<domain>, vault.<domain>, ...). Placeholder until the real
      internal name is chosen.
    '';
  };
}
