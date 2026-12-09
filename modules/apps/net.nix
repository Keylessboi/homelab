# Shared plumbing for the container apps: the `homelab` podman network, firewall
# access from containers to native services on the host, and compatibility paths
# that keep absolute paths stored in the migrated app databases valid.
{ config, lib, pkgs, ... }:
let
  l = import ./lib.nix { inherit lib; };
in
{
  systemd.services."podman-network-${l.netName}" = {
    description = "Podman network ${l.netName} for the container apps";
    wantedBy = [ "multi-user.target" ];
    after = [ "podman.socket" ];
    path = [ pkgs.podman ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      podman network exists ${l.netName} \
        || podman network create --subnet ${l.subnet} --gateway ${l.hostAddr} ${l.netName}
    '';
  };

  # Containers reach native services (Navidrome, FlareSolverr, qBittorrent/slskd via
  # the VPN namespace) on the network gateway. Only these ports, only from podman bridges.
  networking.firewall.interfaces."podman+".allowedTCPPorts = [
    4533 # navidrome
    8191 # flaresolverr
    443 # authentik via Caddy (OIDC discovery from containers)
  ];

  # Old Kubernetes paths (/data/media/music, /data/torrents/...) are stored inside the
  # migrated cellarr/qBittorrent databases. Keep them valid with relative symlinks inside
  # the single media dataset (so hardlinks keep working) and /data -> /tank/media.
  systemd.tmpfiles.settings."11-compat-paths" = {
    "/data".L.argument = "/tank/media";
    "/tank/media/media".L.argument = "library";
    "/tank/media/torrents".L.argument = "downloads/torrents";
    "/tank/media/downloads/torrents/soulseek".L.argument = "../soulseek";
  };
}
