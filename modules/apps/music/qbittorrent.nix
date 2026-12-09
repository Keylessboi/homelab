# qBittorrent from nixpkgs (services.qbittorrent exists on nixos-26.11; qbittorrent
# 5.3.1 vs 5.2.4 in the source), confined to the airvpn namespace, running as media.
# Retention is NOT done by qBittorrent's global share limit: that would remove a
# torrent after 14 days even if it was never imported. The seed-reaper timer
# (reapers.nix) removes torrent + files only after import AND 14 days of seeding
# (30 days on protected trackers). Import is by hardlink (same dataset /tank/media).
# In-progress data lives on the NVMe scratch dataset (rpool/scratch, /srv/scratch);
# finished torrents are moved to /tank/media/downloads/torrents (a cross-dataset copy,
# but the final location is the same tank dataset as the library, so imports hardlink).
# Queueing limits are carried over from the old pod's init script (HDD mirror IOPS
# protection); the protected-forcestart timer keeps private-tracker torrents announcing.
{ config, lib, ... }:
let
  tpl = config.homelab.doppler.secrets."qbittorrent.conf";
in
{
  # Rendered from Doppler into /run/secrets (not a Nix-store file) because it contains the
  # WebUI password hash. Doppler key QBITTORRENT_WEBUI_PBKDF2 (to add) is the text
  # `@ByteArray(salt:hash)`, no quotes. services.qbittorrent copies the file into the
  # profile on start (settings changed in the UI are therefore reset on restart; edit here).
  homelab.doppler.secrets."qbittorrent.conf" = {
    format = "template";
    owner = "media";
    group = "media";
    template = ''
      [LegalNotice]
      Accepted=true

      [BitTorrent]
      Session\DefaultSavePath=/tank/media/downloads/torrents
      Session\TempPathEnabled=true
      Session\TempPath=/srv/scratch/qbittorrent
      Session\Port=42399
      Session\GlobalMaxRatio=-1
      Session\GlobalMaxSeedingMinutes=-1
      Session\QueueingSystemEnabled=true
      Session\MaxActiveDownloads=8
      Session\MaxActiveUploads=16
      Session\MaxActiveTorrents=32
      Session\IgnoreSlowTorrentsForQueueing=false

      [Preferences]
      WebUI\Address=*
      WebUI\Port=8080
      WebUI\Username=travis
      WebUI\Password_PBKDF2="{{QBITTORRENT_WEBUI_PBKDF2}}"
      WebUI\HostHeaderValidation=false
      WebUI\CSRFProtection=true
    '';
  };
  homelab.doppler.consumers = [ "qbittorrent" ];

  services.qbittorrent = {
    enable = true;
    user = "media";
    group = "media";
    profileDir = "/srv/apps/qbittorrent";
    webuiPort = 8080;
    torrentingPort = 42399;
    configFile = tpl.path;
  };

  systemd.tmpfiles.settings."10-qbittorrent" = {
    "/srv/apps/qbittorrent".d = { user = "media"; group = "media"; mode = "0755"; };
    "/srv/scratch/qbittorrent".d = { user = "media"; group = "media"; mode = "0775"; };
    "/tank/media/downloads/torrents".d = { user = "media"; group = "media"; mode = "0775"; };
  };

  systemd.services.qbittorrent = {
    vpnConfinement = {
      enable = true;
      vpnNamespace = "airvpn";
    };
    unitConfig.RequiresMountsFor = [ "/srv/apps/qbittorrent" "/srv/scratch" "/tank/media" ];
    restartTriggers = [ tpl.template ];
  };
}
