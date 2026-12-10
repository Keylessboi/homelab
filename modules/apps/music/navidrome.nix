# Navidrome from nixpkgs (0.65.0, identical to source). State on /srv/apps/navidrome/data is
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
  # Group navidrome-lastfm: LASTFM_API_KEY, LASTFM_SHARED_SECRET.
  sops.secrets = lib.genAttrs [
    "navidrome-lastfm/LASTFM_API_KEY" "navidrome-lastfm/LASTFM_SHARED_SECRET"
  ] (_: { });
  sops.templates."navidrome.env" = {
    restartUnits = [ "navidrome.service" ];
    content = ''
      ND_LASTFM_APIKEY=${config.sops.placeholder."navidrome-lastfm/LASTFM_API_KEY"}
      ND_LASTFM_SECRET=${config.sops.placeholder."navidrome-lastfm/LASTFM_SHARED_SECRET"}
    '';
  };

  services.navidrome = {
    enable = true;
    environmentFile = config.sops.templates."navidrome.env".path;
    settings = {
      # 0.0.0.0 so the Octo container can reach it at the podman gateway; the firewall only
      # opens 4533 to podman bridges (net.nix) and tailscale, never the LAN interface.
      Address = "0.0.0.0";
      Port = 4533;
      # The real path: the nixpkgs module bind-mounts MusicFolder into the sandbox itself, and a
      # second bind onto /music loses to that self-bind (the sandbox saw an empty /music).
      MusicFolder = "/tank/media/library/music";
      DataFolder = "/srv/apps/navidrome/data";
      CacheFolder = "/srv/apps/navidrome/cache";
      LogLevel = "info";
      # Navidrome 0.65 renamed ScanSchedule -> Scanner.Schedule (the old key is ignored and
      # periodic scans were silently off). Weekly, as before; the file watcher covers new files.
      Scanner.Schedule = "@every 168h";
      # Never purge while the migration overlay is in play: a scan that sees an empty /music
      # (overlay missing) would otherwise delete every track with its plays, stars, playlists.
      # After the cutover to Opus it stays "never" until scripts/navidrome-opus-remap.py has moved the
      # plays/stars/playlists of the old .flac rows onto the new .opus rows (docs/music-cutover.md);
      # then set homelab.music.opus.remapPending = false.
      Scanner.PurgeMissing =
        if config.homelab.music.migration.active || config.homelab.music.opus.remapPending then "never" else "full";
      # Old cluster env ND_DEVOFFSETOPTIMIZE: effectively disables the offset-paging optimisation.
      DevOffsetOptimize = 1073741824;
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
    };
    unitConfig.RequiresMountsFor = [ "/srv/apps/navidrome" "/tank/media/library/music" ];
  };

  services.caddy.virtualHosts."navidrome.${domain}".extraConfig = l.protectedSite {
    upstream = "127.0.0.1:4533";
    bypassPaths = [ "/rest" "/rest/*" "/share" "/share/*" ];
  };
}
