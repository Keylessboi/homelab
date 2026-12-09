# Navidrome from nixpkgs (0.65.0, identical to source). Music at
# /tank/media/library/music (read-only for the service), state on /tank/apps/navidrome.
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
in
{
  # Expected variables (names only): ND_LASTFM_APIKEY, ND_LASTFM_SECRET (optional).
  sops.secrets."navidrome/env" = {
    owner = "root";
    mode = "0400";
  };

  services.navidrome = {
    enable = true;
    environmentFile = config.sops.secrets."navidrome/env".path;
    settings = {
      Address = "127.0.0.1";
      Port = 4533;
      MusicFolder = "/tank/media/library/music";
      DataFolder = "/tank/apps/navidrome/data";
      CacheFolder = "/tank/apps/navidrome/cache";
      # TODO: source set an HTTP proxy for outbound metadata calls; confirm if needed.
      LastFM.Enabled = true;
    };
  };

  # Library files are owned by media; read them via the media group.
  systemd.services.navidrome = {
    serviceConfig.SupplementaryGroups = [ "media" ];
    unitConfig.RequiresMountsFor = [ "/tank/apps/navidrome" "/tank/media/library/music" ];
  };

  services.caddy.virtualHosts."navidrome.${domain}".extraConfig = ''
    tls internal
    reverse_proxy 127.0.0.1:4533
  '';
}
