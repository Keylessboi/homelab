# qBittorrent from nixpkgs (services.qbittorrent exists on nixos-26.11; qbittorrent
# 5.3.1 vs 5.2.4 in the source), confined to the airvpn namespace, running as media.
# Retention: stop seeding after 14 days (20160 min) and remove torrent + files.
# Lidarr imports by hardlink (same dataset /tank/media), so the library copy survives.
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
  nsAddr = config.vpnNamespaces.airvpn.namespaceAddress;
  tpl = config.sops.templates."qbittorrent.conf";
in
{
  sops.secrets."qbittorrent/webui-pbkdf2" = {
    owner = "media";
    mode = "0400";
  };

  # Rendered at activation; contains the WebUI password hash from sops, so it is
  # not a Nix-store file. services.qbittorrent copies it into the profile on start
  # (settings changed in the UI are therefore reset on restart; edit here instead).
  sops.templates."qbittorrent.conf" = {
    owner = "media";
    group = "media";
    mode = "0400";
    content = ''
      [LegalNotice]
      Accepted=true

      [BitTorrent]
      Session\DefaultSavePath=/tank/media/downloads/torrents
      Session\TempPathEnabled=true
      Session\TempPath=/tank/media/downloads/torrents/.incomplete
      Session\Port=42399
      Session\GlobalMaxRatio=-1
      Session\GlobalMaxSeedingMinutes=20160
      Session\ShareLimitAction=RemoveWithContent

      [Preferences]
      WebUI\Address=*
      WebUI\Port=8080
      WebUI\Username=admin
      WebUI\Password_PBKDF2="${config.sops.placeholder."qbittorrent/webui-pbkdf2"}"
      WebUI\HostHeaderValidation=false
      WebUI\CSRFProtection=true
    '';
  };

  services.qbittorrent = {
    enable = true;
    user = "media";
    group = "media";
    profileDir = "/tank/apps/qbittorrent";
    webuiPort = 8080;
    torrentingPort = 42399;
    configFile = tpl.path;
  };

  systemd.tmpfiles.settings."10-qbittorrent" = {
    "/tank/apps/qbittorrent".d = { user = "media"; group = "media"; mode = "0755"; };
    "/tank/media/downloads/torrents".d = { user = "media"; group = "media"; mode = "0775"; };
  };

  systemd.services.qbittorrent = {
    vpnConfinement = {
      enable = true;
      vpnNamespace = "airvpn";
    };
    unitConfig.RequiresMountsFor = [ "/tank/apps/qbittorrent" "/tank/media" ];
    restartTriggers = [ tpl.content ];
  };

  services.caddy.virtualHosts."qbittorrent.${domain}".extraConfig = ''
    tls internal
    reverse_proxy ${nsAddr}:8080
  '';
}
