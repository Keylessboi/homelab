# VPN-Confinement namespace "airvpn" (AirVPN WireGuard). The namespace has only the
# wg route, so there is no leak path if the tunnel drops (kill switch). Services
# join with systemd.services.<name>.vpnConfinement; the WebUIs are reached from the
# host at the namespace address (192.168.15.1 by default).
# Account details (keys, endpoint, address) live only in the sops wg-quick file.
{ config, lib, ... }:
{
  sops.secrets."vpn/airvpn-wg.conf" = {
    owner = "root";
    mode = "0400";
  };

  vpnNamespaces.airvpn = {
    enable = true;
    wireguardConfigFile = config.sops.secrets."vpn/airvpn-wg.conf".path;
    # Host side of the bridge (default 192.168.15.5) and the LAN may reach the namespace.
    allowedIngress = [ "192.168.15.0/24" "192.168.1.0/24" ];
    # Web UIs exposed to the host (qbittorrent 8080, slskd 5030).
    portMappings = [ 8080 5030 ];
    # AirVPN forwarded ports opened on the tunnel side: qbittorrent, slskd.
    vpn.allowedTCPPorts = [ 42399 6874 ];
    vpn.allowedUDPPorts = [ 42399 6874 ];
  };
}
