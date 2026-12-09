{ config, ... }:
{
  # Public sites on sandstorm.chat get certificates via ACME (Caddy default).
  # App modules add vhosts via services.caddy.virtualHosts.
  services.caddy.enable = true;
  # ACME account + certificates on the NVMe dataset rpool/apps/caddy (replicated hourly).
  services.caddy.dataDir = "/srv/apps/caddy";
  systemd.tmpfiles.settings."10-caddy-data"."/srv/apps/caddy".d = {
    user = config.services.caddy.user;
    group = config.services.caddy.group;
    mode = "0750";
  };
  systemd.services.caddy.unitConfig.RequiresMountsFor = [ "/srv/apps/caddy" ];
}
