{ ... }:
{
  # Public sites on sandstorm.chat get certificates via ACME (Caddy default).
  # App modules add vhosts via services.caddy.virtualHosts.
  services.caddy.enable = true;
}
