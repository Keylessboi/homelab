# cellarr (replaces Lidarr). Source: deployment cellarr-shadow in namespace lidarr, one pod with
#   - cellarr   ghcr.io/keylessboi/cellarr@sha256:bb22...   (Lidarr-compatible API on 8686,
#               native API on 9494; env CELLARR_*), data dir /cellarr
#   - sidecar   ghcr.io/hotio/lidarr:testing-3.1.3.4987@sha256:6b63...  (plugin host on 8687,
#               config /config incl. the AppleMusicarr plugin copied there by an init container)
# Reproduced as two podman containers; the sidecar joins the cellarr container's network
# namespace (--network=container:), exactly like a pod, so cellarr reaches it on 127.0.0.1:8687.
# The `migrate` init container (Lidarr DB -> cellarr) already ran in the cluster
# (/cellarr/.migrated-from-lidarr exists), so the migrated data dir is simply reused.
#
# Port 8686 is published on loopback for Caddy (lidarr.<domain>, behind Authentik forward auth)
# and the reaper timers. Old in-cluster service names stored in cellarr's database/settings keep
# resolving through network aliases and --add-host entries (qBittorrent, slskd, Navidrome,
# FlareSolverr, lidarr-downloader, lucida-solver, applemusic-*), so no setting has to be edited.
#
# Dependencies found in the source pod's config: NONE of lidarr-downloader, applemusic-decryptor
# or lucida-solver is referenced by cellarr's environment; they are configured inside cellarr's
# own database and via the ingress path /applemusic, so they are ported alongside
# (lidarr-downloader, lucida-solver enabled; applemusic-* in custom-containers.nix).
{ config, lib, ... }:
let
  l = import ../lib.nix { inherit lib; };
  domain = config.homelab.apps.domain;
  nsAddr = config.vpnNamespaces.airvpn.namespaceAddress;
  cellarrImage = "ghcr.io/keylessboi/cellarr@sha256:bb2241884137f214a89545ada7e9ea0011c152f1046b70721c868dcf5509cc76";
  sidecarImage = "ghcr.io/hotio/lidarr:testing-3.1.3.4987@sha256:6b63373eb6578f176b20dde875a4359b5852c93868071684731ab02bf3cdffd8";
  addHosts = l.compatHosts nsAddr;
  unitDeps = {
    after = [ "podman-network-${l.netName}.service" ];
    requires = [ "podman-network-${l.netName}.service" ];
    unitConfig.RequiresMountsFor = [ "/srv/apps/cellarr" "/tank/media" ];
  };
  user = "1000:1001"; # media:media (the cluster ran uid/gid 1000:1000; chown the migrated dirs)
in
{
  # Groups: lidarr-api/LIDARR_API_KEY (the cellarr API key, so existing clients keep working) and
  # cellarr-sidecar/CELLARR_SIDECAR_KEY (any random value shared by cellarr and its sidecar; the
  # old cluster has one in secret lidarr/cellarr-sidecar).
  sops.secrets = lib.genAttrs [
    "lidarr-api/LIDARR_API_KEY" "cellarr-sidecar/CELLARR_SIDECAR_KEY"
  ] (_: { });
  sops.templates = {
    "cellarr.env" = {
      restartUnits = [ "podman-cellarr.service" ];
      content = ''
        CELLARR_API__API_KEY=${config.sops.placeholder."lidarr-api/LIDARR_API_KEY"}
        CELLARR_PLUGINS__DOTNET_SIDECAR_KEY=${config.sops.placeholder."cellarr-sidecar/CELLARR_SIDECAR_KEY"}
      '';
    };
    "cellarr-sidecar.env" = {
      restartUnits = [ "podman-cellarr-sidecar.service" ];
      content = ''
        LIDARR__AUTH__APIKEY=${config.sops.placeholder."cellarr-sidecar/CELLARR_SIDECAR_KEY"}
      '';
    };
    "lidarr-downloader.env" = {
      restartUnits = [ "podman-lidarr-downloader.service" ];
      content = ''
        LIDARR_API_KEY=${config.sops.placeholder."lidarr-api/LIDARR_API_KEY"}
      '';
    };
  };

  virtualisation.oci-containers.containers = {
    cellarr = {
      image = cellarrImage;
      autoStart = true;
      cmd = [ "run" ];
      inherit user;
      environment = {
        CELLARR_DATA_DIR = "/cellarr";
        CELLARR_API__BIND = "0.0.0.0";
        CELLARR_API__PORT = "9494";
        CELLARR_MUSIC__LIDARR_PORT = "8686";
        CELLARR_PLUGINS__DOTNET_SIDECAR_URL = "http://127.0.0.1:8687";
        CELLARR_PLUGINS__DOTNET_SIDECAR_ROOT = "/data/torrents/cellarr-sidecar-staging";
        TZ = "UTC";
      };
      environmentFiles = [ config.sops.templates."cellarr.env".path ];
      volumes = [
        "/srv/apps/cellarr/data:/cellarr"
        # Whole media dataset as /data so hardlinks work; /data/media -> library and
        # /data/torrents -> downloads/torrents are symlinks inside it (net.nix).
        "/tank/media:/data"
      ];
      ports = [ "127.0.0.1:8686:8686" ];
      extraOptions = [
        "--network=${l.netName}"
        "--ip=${l.cellarrAddr}" # fixed so Prowlarr in the VPN namespace can reach it (prowlarr.nix)
        "--network-alias=lidarr.lidarr.svc.cluster.local"
        "--network-alias=cellarr-shadow.lidarr.svc.cluster.local"
        "--network-alias=cellarr"
        "--read-only"
        "--tmpfs=/tmp:size=256m"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
      ] ++ addHosts;
    };

    cellarr-sidecar = {
      image = sidecarImage;
      autoStart = true;
      entrypoint = "/app/bin/Lidarr";
      cmd = [ "--nobrowser" "--data=/config" ];
      inherit user;
      environment = {
        LIDARR__SERVER__PORT = "8687";
        TZ = "UTC";
        HOME = "/config";
      };
      environmentFiles = [ config.sops.templates."cellarr-sidecar.env".path ];
      volumes = [
        "/srv/apps/cellarr/sidecar-config:/config"
        "/tank/media/downloads/torrents:/data/torrents"
      ];
      dependsOn = [ "cellarr" ];
      extraOptions = [
        "--network=container:cellarr"
        "--read-only"
        "--tmpfs=/tmp:size=1g"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
      ];
    };

    lidarr-downloader = {
      # Source: deployment lidarr-downloader in namespace downloads (YouTube/yt-dlp downloader
      # driven by the Lidarr API, here cellarr). Library at /music, staging at /downloads.
      image = "docker.io/angrido/lidarr-downloader@sha256:8cd0a8dda8d915383d05d1907700c66aca77e6f1fd70a8e1a08d1d4dcc4c0d6e";
      autoStart = true;
      inherit user;
      environment = {
        UMASK = "002";
        LIDARR_URL = "http://cellarr:8686";
        DOWNLOAD_PATH = "/downloads";
        LIDARR_PATH = "/music";
        PYTHONDONTWRITEBYTECODE = "1";
        HOME = "/tmp";
      };
      environmentFiles = [ config.sops.templates."lidarr-downloader.env".path ];
      volumes = [
        "/srv/apps/cellarr/lidarr-downloader:/config"
        "/tank/media/library/music:/music"
        "/tank/media/downloads/torrents/youtube:/downloads"
      ];
      dependsOn = [ "cellarr" ];
      extraOptions = [
        "--network=${l.netName}"
        "--network-alias=lidarr-downloader.downloads.svc.cluster.local"
        "--read-only"
        "--tmpfs=/tmp:size=2g"
        "--cap-drop=ALL"
      ];
    };

    lucida-solver = {
      # Source: deployment lucida-solver in namespace lidarr: tiny stdlib HTTP proxy that
      # serves lucida.to through FlareSolverr for the Lidarr plugin (script in scripts/).
      image = "docker.io/library/python:3.15-alpine3.25@sha256:f45f653bdb4fe612ace86462b88f185fbcd54d2a000bff80be87fc09e1605732";
      autoStart = true;
      cmd = [ "python3" "/app/solver.py" ];
      environment = {
        FLARESOLVERR = "http://${l.hostAddr}:8191/v1";
        UPSTREAM = "https://lucida.to";
        PORT = "8080";
      };
      volumes = [ "${./scripts/lucida-solver.py}:/app/solver.py:ro" ];
      extraOptions = [
        "--network=${l.netName}"
        "--network-alias=lucida-solver.lidarr.svc.cluster.local"
        "--network-alias=lucida-solver"
        "--read-only"
        "--cap-drop=ALL"
      ];
    };
  };

  systemd.services = {
    podman-cellarr = unitDeps;
    podman-cellarr-sidecar = unitDeps // {
      # Shares the cellarr container's network namespace: restart together.
      bindsTo = [ "podman-cellarr.service" ];
    };
    podman-lidarr-downloader = unitDeps;
    podman-lucida-solver = unitDeps;
  };

  systemd.tmpfiles.settings."10-cellarr" = {
    "/srv/apps/cellarr".d = { user = "media"; group = "media"; mode = "0755"; };
    "/srv/apps/cellarr/data".d = { user = "media"; group = "media"; mode = "0755"; };
    "/srv/apps/cellarr/sidecar-config".d = { user = "media"; group = "media"; mode = "0755"; };
    "/srv/apps/cellarr/lidarr-downloader".d = { user = "media"; group = "media"; mode = "0755"; };
    "/tank/media/downloads/torrents/cellarr-sidecar-staging".d = { user = "media"; group = "media"; mode = "0775"; };
    "/tank/media/downloads/torrents/youtube".d = { user = "media"; group = "media"; mode = "0775"; };
  };

  # lidarr.<domain> (previously the Lidarr ingress, now cellarr's Lidarr-compatible API/UI).
  # Everything behind Authentik forward auth; /applemusic goes to the Apple Music decryptor
  # when that optional container is enabled.
  services.caddy.virtualHosts."lidarr.${domain}".extraConfig = l.protectedSite {
    upstream = "127.0.0.1:8686";
    extraHandles = lib.optionalString config.homelab.music.custom.applemusic-decryptor.enable ''
      handle /applemusic* {
        ${l.forwardAuth}
        reverse_proxy 127.0.0.1:8688
      }
    '';
  };
}
