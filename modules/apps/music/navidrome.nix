# Navidrome from nixpkgs (0.65.0, identical to source). State on /tank/apps/navidrome/data is
# the migrated navidrome-data-nas-tank volume (navidrome.db: users, passwords, playlists, stars),
# so existing accounts keep working. The library is bind-mounted read-only at /music inside the
# service's mount namespace because the database stores the library root as /music.
#
# Public site navidrome.<domain> (as in the cluster): everything behind Authentik forward auth
# (Navidrome trusts the X-authentik-username header from Caddy on loopback only), except the
# Subsonic API (/rest) and public shares (/share), which bypass forward auth with the identity
# headers stripped, so Subsonic clients keep working.
{ config, lib, ... }:
let
  l = import ../lib.nix { inherit lib; };
  domain = config.homelab.apps.domain;
in
{
  # Expected variables (names only): ND_LASTFM_APIKEY, ND_LASTFM_SECRET.
  sops.secrets."navidrome/env" = {
    owner = "root";
    mode = "0400";
  };

  services.navidrome = {
    enable = true;
    environmentFile = config.sops.secrets."navidrome/env".path;
    settings = {
      # 0.0.0.0 so the Octo container can reach it at the podman gateway; the firewall only
      # opens 4533 to podman bridges (net.nix) and tailscale, never the LAN interface.
      Address = "0.0.0.0";
      Port = 4533;
      MusicFolder = "/music";
      DataFolder = "/tank/apps/navidrome/data";
      CacheFolder = "/tank/apps/navidrome/cache";
      LogLevel = "info";
      ScanSchedule = "168h";
      Scanner.PurgeMissing = "full";
      SessionTimeout = "720h";
      EnableSharing = true;
      ReverseProxyWhitelist = "127.0.0.1/32";
      ReverseProxyUserHeader = "X-authentik-username";
      LastFM.Enabled = true;
      # TODO: the cluster sent Navidrome's outbound (Last.fm/metadata) traffic through the gluetun
      # HTTP proxy (HTTP_PROXY/HTTPS_PROXY). Not reproduced: it now egresses directly.
    };
  };

  # Library files are owned by media; read them via the media group.
  systemd.services.navidrome = {
    serviceConfig = {
      SupplementaryGroups = [ "media" ];
      BindReadOnlyPaths = [ "/tank/media/library/music:/music" ];
    };
    unitConfig.RequiresMountsFor = [ "/tank/apps/navidrome" "/tank/media/library/music" ];
  };

  services.caddy.virtualHosts."navidrome.${domain}".extraConfig = l.protectedSite {
    upstream = "127.0.0.1:4533";
    bypassPaths = [ "/rest" "/rest/*" "/share" "/share/*" ];
  };
}
