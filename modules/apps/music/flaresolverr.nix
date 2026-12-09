# FlareSolverr from nixpkgs (3.5.2, identical to source); used by Lidarr/indexers.
# Listens on 8191 on the host; reachable from podman bridges (net.nix) and tailscale, not the LAN.
{ ... }:
{
  services.flaresolverr = {
    enable = true;
    port = 8191;
  };
}
