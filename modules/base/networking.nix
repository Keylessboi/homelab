{ ... }:
{
  networking.useDHCP = false;
  # Reserve 192.168.1.67 for this MAC on the router.
  networking.interfaces.enp42s0.useDHCP = true;
  # Second LAN address: the router's port forward for the public sites (80/443)
  # points here (it was the k3s/MetalLB ingress IP). Only bring this host up
  # after the k3s ingress is stopped, or the two will fight over the address.
  networking.interfaces.enp42s0.ipv4.addresses = [
    {
      address = "192.168.1.240";
      prefixLength = 24;
    }
  ];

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
