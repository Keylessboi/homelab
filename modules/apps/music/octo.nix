# Octo stack (Subsonic downloader/proxy) from namespace downloads (+ bgutil in lidarr):
#   octo               ghcr.io/winters27/octo:2026.11.15@sha256:6b61...      (Subsonic-facing, port 8080)
#   octo-sonic         ghcr.io/winters27/octo-sonic:2026.11.15@sha256:4dbc...  (audio analysis, read-only library)
#   octo-yt-dlp-shim   ghcr.io/winters27/octo-yt-dlp-shim:2026.11.15@sha256:1a7c...
#   bgutil-provider    docker.io/brainicism/bgutil-ytdlp-pot-provider:2.0.2-node (yt-dlp PO tokens, 4416)
# All on the `homelab` podman network with the old cluster service names as aliases, so the
# values stored in Octo's config (/app/config) keep working. None of them used the VPN in the
# cluster (no proxy env; Octo talks to slskd inside the VPN namespace over the namespace
# address), so none joins the airvpn namespace. Octo's config/db (the Subsonic admin link,
# generated playlists, ...) is the migrated /srv/apps/octo/config directory: no new passwords.
{ config, lib, ... }:
let
  l = import ../lib.nix { inherit lib; };
  domain = config.homelab.apps.domain;
  nsAddr = config.vpnNamespaces.airvpn.namespaceAddress;
  user = "1000:1001";
  hasMornye = config.homelab.music.mornye.enable;
  unitDeps = {
    after = [ "podman-network-${l.netName}.service" ];
    requires = [ "podman-network-${l.netName}.service" ];
    unitConfig.RequiresMountsFor = [ "/srv/apps/octo" "/tank/media" ];
  };
  hardened = [ "--cap-drop=ALL" "--security-opt=no-new-privileges" ];
in
{
  # Groups: octo (NAVIDROME_USER/NAVIDROME_PASS = the Navidrome admin Octo uses, LASTFM_API_KEY exist;
  # NTFY_URL added by hand), slskd (SLSKD_WEB_USERNAME/SLSKD_WEB_PASSWORD, the slskd web login),
  # mornye (WEB_TOKEN, declared in mornye.nix; shared with Octo's Spotiflac client).
  sops.secrets = lib.genAttrs [
    "octo/NAVIDROME_USER" "octo/NAVIDROME_PASS" "octo/LASTFM_API_KEY" "octo/NTFY_URL"
    "slskd/SLSKD_WEB_USERNAME" "slskd/SLSKD_WEB_PASSWORD"
  ] (_: { });
  sops.templates."octo.env" = {
    restartUnits = [ "podman-octo.service" ];
    content = ''
      Subsonic__AdminUsername=${config.sops.placeholder."octo/NAVIDROME_USER"}
      Subsonic__AdminPassword=${config.sops.placeholder."octo/NAVIDROME_PASS"}
      Soulseek__Username=${config.sops.placeholder."slskd/SLSKD_WEB_USERNAME"}
      Soulseek__Password=${config.sops.placeholder."slskd/SLSKD_WEB_PASSWORD"}
      LastFm__ApiKey=${config.sops.placeholder."octo/LASTFM_API_KEY"}
      Notifications__NtfyUrl=${config.sops.placeholder."octo/NTFY_URL"}
    '';
  };

  # Big by design (D-20261219-1): Octo (a Rust binary, glibc malloc) keeps bounded in-memory caches (cover art up
  # to 256 MiB, Apple catalog 32 MiB, generated playlists, chart and metadata maps) and the glibc heap keeps its
  # high-water mark, so it sits at ~1.0-1.5 GiB anon and plateaus. Exempt from the leakwatch size rule only;
  # growth and OOM checks still apply.
  homelab.leakwatch.bigUnits = [ "podman-octo.service" ];

  virtualisation.oci-containers.containers = {
    octo = {
      image = "ghcr.io/winters27/octo:2026.11.15@sha256:6b611939cc93105e0e7bb02168fcd5c229675b10d63650f2e601fd9224d8d523";
      autoStart = true;
      inherit user;
      environment = {
        ASPNETCORE_ENVIRONMENT = "Production";
        TZ = "UTC";
        MALLOC_ARENA_MAX = "2";
        MALLOC_TRIM_THRESHOLD_ = "131072";
        Subsonic__Url = "http://navidrome.navidrome.svc.cluster.local:4533";
        Subsonic__AutoDetectDownloadPath = "false";
        Subsonic__DownloadSource = "Soulseek";
        Subsonic__FolderStructure = "Organized";
        # Lossless first: Soulseek (FLAC preferred) -> Mornye (Spotiflac__Placement
        # AfterSoulseek) -> YouTube (lossy Opus last resort, songs only).
        Subsonic__HeartDownloadSources__0__Source = "Soulseek";
        Subsonic__HeartDownloadSources__0__SongEnabled = "true";
        Subsonic__HeartDownloadSources__0__AlbumEnabled = "true";
        Subsonic__HeartDownloadSources__1__Source = "YouTube";
        Subsonic__HeartDownloadSources__1__SongEnabled = "true";
        Subsonic__HeartDownloadSources__1__AlbumEnabled = "false";
        # Subsonic__HeartDownloadSources__2__Source = "Lidarr";  # retired: cellarr/Lidarr
        GeneratedPlaylists__LikedSongsMax = "5000";
        Library__DownloadPath = "/music";
        Soulseek__BaseUrl = "http://slskd.downloads.svc.cluster.local:5030";
        Soulseek__PreferredExtension = "flac";
        Soulseek__SearchWaitSeconds = "30";
        YouTube__ShimUrl = "http://octo-yt-dlp-shim.downloads.svc.cluster.local:8080";
        Notifications__NotifyDownloadStarted = "false";
        Notifications__NotifyDownloadCompleted = "true";
        Notifications__NotifyDownloadFailed = "true";
        Notifications__NotifyAlbumCompleted = "true";
        Notifications__NotifyLosslessFallback = "false";
      } // lib.optionalAttrs hasMornye {
        Spotiflac__Enabled = "true";
        Spotiflac__Url = "http://mornye:8000";
        Spotiflac__Quality = "LOSSLESS";
        Spotiflac__Services = "";
        Spotiflac__Folder = "";
        Spotiflac__Placement = "AfterSoulseek";
        Spotiflac__TimeoutSeconds = "600";
        Spotiflac__AtOnce = "2";
      };
      environmentFiles = [ config.sops.templates."octo.env".path ]
        ++ lib.optional hasMornye "/var/lib/mornye-token/token.env";
      volumes = [
        "/tank/media/library/music:/music"
        "/tank/media:/data"
        "/srv/apps/octo/config:/app/config"
      ];
      ports = [ "127.0.0.1:5274:8080" ];
      dependsOn = [ "octo-yt-dlp-shim" ] ++ lib.optional hasMornye "mornye";
      extraOptions = [
        "--network=${l.netName}"
        "--network-alias=octo.downloads.svc.cluster.local"
        "--network-alias=octo"
      ] ++ hardened ++ l.compatHosts nsAddr;
    };

    octo-sonic = {
      image = "ghcr.io/winters27/octo-sonic:2026.11.15@sha256:4dbc9c8003ac569773c7e2e0b397f7ce2e731ad32d24322493e808b815a0cdd5";
      autoStart = true;
      inherit user;
      environment = {
        MUSIC_ROOT = "/music";
        ANALYSE_CONCURRENCY = "1";
        SONIC_ENABLED = "true";
      };
      volumes = [ "/tank/media/library/music:/music:ro" ];
      extraOptions = [
        "--network=${l.netName}"
        "--network-alias=octo-sonic.downloads.svc.cluster.local"
        "--network-alias=octo-sonic"
        "--read-only"
        "--tmpfs=/tmp:size=256m"
      ] ++ hardened;
    };

    octo-yt-dlp-shim = {
      image = "ghcr.io/winters27/octo-yt-dlp-shim:2026.11.15@sha256:1a7c445b50e3f7e30306026288f193bee93e3431de85f197e21077696bc695e1";
      autoStart = true;
      environment.MAX_CONCURRENT_YTDLP = "3";
      extraOptions = [
        "--network=${l.netName}"
        "--network-alias=octo-yt-dlp-shim.downloads.svc.cluster.local"
        "--network-alias=octo-yt-dlp-shim"
      ];
    };

    bgutil-provider = {
      image = "docker.io/brainicism/bgutil-ytdlp-pot-provider:2.0.2-node@sha256:d7d34108b76e52c7d3b575fe9e797e4bf41c1b2a08f80c5292eff6f851ce8472";
      autoStart = true;
      extraOptions = [
        "--network=${l.netName}"
        "--network-alias=bgutil-provider.lidarr.svc.cluster.local"
        "--network-alias=bgutil-provider"
      ];
    };
  };

  systemd.services = {
    podman-octo = unitDeps;
    podman-octo-sonic = unitDeps;
    podman-octo-yt-dlp-shim = unitDeps;
    podman-bgutil-provider = unitDeps;
  };

  systemd.tmpfiles.settings."10-octo" = {
    "/srv/apps/octo".d = { user = "media"; group = "media"; mode = "0755"; };
    "/srv/apps/octo/config".d = { user = "media"; group = "media"; mode = "0755"; };
  };

  # octo.<domain>: the whole site behind Authentik forward auth except the Subsonic API
  # (/rest), which clients authenticate themselves (identity headers stripped, as before).
  services.caddy.virtualHosts."octo.${domain}".extraConfig = l.protectedSite {
    upstream = "127.0.0.1:5274";
    bypassPaths = [ "/rest" "/rest/*" ];
  };
}
