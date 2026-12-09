{ ... }:
{
  networking.useDHCP = false;
  # Reserve 192.168.1.67 for this MAC on the router.
  networking.interfaces.enp42s0.useDHCP = true;

  networking.firewall = {
    enable = true;
    # LAN: SSH and the reverse proxy only.
    allowedTCPPorts = [
      22
      80
      443
    ];
    # Service ports are reachable only over the tailnet.
    trustedInterfaces = [ "tailscale0" ];
  };
}
