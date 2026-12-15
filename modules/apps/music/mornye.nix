# Mornye (formerly SpotiFLAC) beside Octo, on the shared homelab podman network.
# Octo's Spotiflac download source asks Mornye for songs its other heart sources
# (Soulseek, YouTube) cannot supply. Mornye is NOT a library server and publishes no
# host port: it listens on the podman network only (http://mornye:8000), protected by
# MORNYE_WEB_TOKEN, and mounts the same music folder at /music as Octo so the files it
# saves into Octo's hidden folder pass Octo's checks and import normally.
#
# The shared Octo/Mornye web token is generated once on the host in
# /var/lib/mornye-token/token.env (root-only StateDirectory, never in this repo), so no
# sops entry is needed; both containers read the same environment file.
# Extensions live in /srv/apps/mornye/data/extensions; see docs/mornye.md.
{ config, lib, pkgs, ... }:
let
  l = import ../lib.nix { inherit lib; };
  cfg = config.homelab.music.mornye;
  user = "1000:1001";
  unitDeps = {
    after = [ "podman-network-${l.netName}.service" ];
    requires = [ "podman-network-${l.netName}.service" ];
    unitConfig.RequiresMountsFor = [ "/srv/apps/mornye" "/tank/media" ];
  };
in
{
  options.homelab.music.mornye = {
    enable = lib.mkEnableOption "Mornye web/download server for Octo" // { default = true; };
    image = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/mornyeapp/mornye-python@sha256:f228f25073610001225bf0128d22b6f406ab8f9312bee3d3f2c92f9ab65765e7";
      description = "Pinned Mornye container image (2.3.x line).";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.mornye-token = {
      description = "Generate the shared Mornye/Octo web token";
      wantedBy = [ "multi-user.target" "podman-mornye.service" "podman-octo.service" ];
      before = [ "podman-mornye.service" "podman-octo.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = "mornye-token";
        StateDirectoryMode = "0755";
      };
      script = ''
        set -eu
        umask 077
        f=/var/lib/mornye-token/token.env
        if [ ! -s "$f" ]; then
          token=$(${pkgs.openssl}/bin/openssl rand -hex 32)
          printf 'MORNYE_WEB_TOKEN=%s\nSpotiflac__Token=%s\n' "$token" "$token" > "$f"
        fi
      '';
    };

    virtualisation.oci-containers.containers.mornye = {
      inherit (cfg) image;
      autoStart = true;
      inherit user;
      cmd = [ "--web" "--host" "0.0.0.0" "--port" "8000" ];
      environment = {
        TZ = "UTC";
        MORNYE_DATA_DIR = "/data";
        MORNYE_DOWNLOAD_DIR = "/music";
        MORNYE_ANIMATED_ARTWORKS_ENABLED = "0";
        MORNYE_PROGRESS_BARS = "0";
      };
      environmentFiles = [ "/var/lib/mornye-token/token.env" ];
      volumes = [
        "/srv/apps/mornye/data:/data"
        "/tank/media/library/music:/music"
      ];
      # No published port: Octo reaches it on the podman network only. /dev/shm for
      # Chromium if an extension ever hits a browser check; --read-only keeps the image
      # immutable and all state is in /data or tmpfs.
      extraOptions = [
        "--network=${l.netName}"
        "--network-alias=mornye"
        "--network-alias=spotiflac"
        "--shm-size=1g"
        "--tmpfs=/tmp:size=1g"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        "--read-only"
      ];
    };

    systemd.services.podman-mornye = unitDeps;

    systemd.tmpfiles.settings."10-mornye" = {
      "/srv/apps/mornye".d = { user = "media"; group = "media"; mode = "0755"; };
      "/srv/apps/mornye/data".d = { user = "media"; group = "media"; mode = "0755"; };
    };
  };
}
