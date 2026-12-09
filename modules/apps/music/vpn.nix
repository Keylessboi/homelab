# VPN-Confinement namespace "airvpn" (AirVPN WireGuard), replacing the gluetun sidecar
# of the old qBittorrent pod. The namespace has only the wg route, so there is no
# leak path if the tunnel drops (kill switch). qBittorrent and slskd join with
# systemd.services.<name>.vpnConfinement; their web UIs are reached from the host
# (and from the podman network) at the namespace address (192.168.15.1 by default).
# Account details (keys, endpoint, address) are rendered from the sops file (airvpn.conf, see below).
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
  # wg-quick file rendered by sops-nix from group `airvpn`: AIRVPN_PRIVATE_KEY, AIRVPN_PRESHARED_KEY,
  # AIRVPN_ADDRESSES (comma separated, wg-quick Address syntax) exist in the old cluster;
  # AIRVPN_WG_PUBLIC_KEY (the AirVPN server's public key) and AIRVPN_WG_ENDPOINT (host:port of
  # the chosen server) are added by hand. DNS and MTU are AirVPN's standard WireGuard values.
  sops.secrets = lib.genAttrs [
    "airvpn/AIRVPN_PRIVATE_KEY"
    "airvpn/AIRVPN_PRESHARED_KEY"
    "airvpn/AIRVPN_ADDRESSES"
    "airvpn/AIRVPN_WG_PUBLIC_KEY"
    "airvpn/AIRVPN_WG_ENDPOINT"
  ] (_: { });
  sops.templates."airvpn.conf" = {
    restartUnits = [ "airvpn.service" ];
    content = ''
      [Interface]
      PrivateKey = ${config.sops.placeholder."airvpn/AIRVPN_PRIVATE_KEY"}
      Address = ${config.sops.placeholder."airvpn/AIRVPN_ADDRESSES"}
      DNS = 10.128.0.1
      MTU = 1320

      [Peer]
      PublicKey = ${config.sops.placeholder."airvpn/AIRVPN_WG_PUBLIC_KEY"}
      PresharedKey = ${config.sops.placeholder."airvpn/AIRVPN_PRESHARED_KEY"}
      Endpoint = ${config.sops.placeholder."airvpn/AIRVPN_WG_ENDPOINT"}
      AllowedIPs = 0.0.0.0/0, ::/0
      PersistentKeepalive = 15
    '';
  };

  vpnNamespaces.airvpn = {
    enable = true;
    wireguardConfigFile = config.sops.templates."airvpn.conf".path;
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
