{ ... }:
{
  # Skeleton only. App modules add vhosts via services.caddy.virtualHosts.
  # Internal hostnames, internal CA (no public ACME, no public exposure).
  services.caddy = {
    enable = true;
    globalConfig = ''
      local_certs
    '';
  };
}
