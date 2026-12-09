# VPN-Confinement namespace "airvpn" (AirVPN WireGuard), replacing the gluetun sidecar
# of the old qBittorrent pod. The namespace has only the wg route, so there is no
# leak path if the tunnel drops (kill switch). qBittorrent and slskd join with
# systemd.services.<name>.vpnConfinement; their web UIs are reached from the host
# (and from the podman network) at the namespace address (192.168.15.1 by default).
# Account details (keys, endpoint, address) live only in the sops wg-quick file.
#
# Which workloads need the VPN: only qBittorrent, slskd (and the optional seedboxapi and
# socks5 helpers in custom-containers.nix). Octo, cellarr, the yt-dlp shim, lidarr-downloader
# and Navidrome had no proxy configured in the cluster (except Navidrome's HTTP_PROXY to
# the gluetun proxy, see navidrome.nix) and egress directly.
{ config, lib, ... }:
let
  l = import ../lib.nix { inherit lib; };
in
{
  sops.secrets."vpn/airvpn-wg.conf" = {
    owner = "root";
    mode = "0400";
  };

  vpnNamespaces.airvpn = {
    enable = true;
    wireguardConfigFile = config.sops.secrets."vpn/airvpn-wg.conf".path;
    # LAN and the podman network (cellarr, octo, qui, lidarr-downloader) may reach the namespace.
    accessibleFrom = [ "192.168.1.0/24" l.subnet ];
    # Web UIs exposed on the host (qBittorrent 8080, slskd 5030).
    portMappings = [
      { from = 8080; to = 8080; }
      { from = 5030; to = 5030; }
    ];
    # AirVPN forwarded ports opened on the tunnel side: qBittorrent, slskd.
    openVPNPorts = [
      { port = 42399; protocol = "both"; }
      { port = 6874; protocol = "both"; }
    ];
  };
}
