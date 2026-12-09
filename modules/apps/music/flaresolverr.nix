# FlareSolverr from nixpkgs (3.5.2, identical to source); used by Lidarr/indexers.
# Listens on 8191 on the host; the firewall does not open it (LAN gets only 22/80/443).
{ ... }:
{
  services.flaresolverr = {
    enable = true;
    port = 8191;
  };
}
