# Static LAN configuration, identical in the initrd (for the SSH unlock) and the running
# system. Matched by name pattern "en*" (the only wired NIC), so a different predictable
# interface name cannot leave the box without an address. Reserve 192.168.1.67 for this
# machine on the router as well.
{ ... }:
let
  gateway = "192.168.1.1";
in
{
  networking.useDHCP = false;
  networking.useNetworkd = true;
  networking.nameservers = [
    gateway
    "1.1.1.1"
  ];

  # No LLMNR (UDP/TCP 5355) and no mDNS (UDP 5353) responder: nothing here uses name resolution by
  # multicast (no avahi, names come from the router and DNS), and LLMNR/mDNS answer anyone on the LAN
  # (spoofing target). Closes the non-loopback listener the smoke test reported (net.listen-extra 5355).
  services.resolved.settings.Resolve = {
    LLMNR = "false";
    MulticastDNS = "false";
  };

  systemd.network.networks."10-lan" = {
    matchConfig.Name = "en*";
    address = [
      "192.168.1.67/24"
      # Second LAN address: the router's port forward for the public sites (80/443)
      # points here (it was the k3s/MetalLB ingress IP). The old k3s is gone with the wipe.
      "192.168.1.240/24"
    ];
    routes = [ { Gateway = gateway; } ];
    networkConfig.DHCP = "no";
    linkConfig.RequiredForOnline = "routable";
  };
  # Do not hold up boot for long waiting on the network.
  systemd.network.wait-online = {
    anyInterface = true;
    timeout = 30;
  };

  # Same static address in the initrd (r8169 loaded in hardware.nix).
  boot.initrd.systemd.network = {
    enable = true;
    networks."10-lan" = {
      matchConfig.Name = "en*";
      address = [ "192.168.1.67/24" ];
      routes = [ { Gateway = gateway; } ];
      networkConfig.DHCP = "no";
    };
  };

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
