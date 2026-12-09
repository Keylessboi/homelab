# Lidarr from nixpkgs (3.1.6.5079; source ran hotio 3.1.3.4987, i.e. an upgrade, the
# SQLite DB migrates forward only). Runs as media on the host network (indexers are
# reached directly; qBittorrent via the airvpn namespace address).
# Settings kept in Lidarr's own DB/config.xml under /tank/apps/lidarr.
# TODO (in the Lidarr UI after restore): qBittorrent host = namespace address
# (192.168.15.1:8080); keep "Use Hardlinks instead of Copy" ON; leave "Remove
# Completed" OFF for the torrent client (qBittorrent removes after 14 d seeding);
# enable it for the Soulseek client / import mode Move so soulseek files do not stay.
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
in
{
  # Expected contents (names only): LIDARR__AUTH__APIKEY=<hex>
  sops.secrets."lidarr/env" = {
    owner = "root";
    mode = "0400";
  };

  services.lidarr = {
    enable = true;
    user = "media";
    group = "media";
    dataDir = "/tank/apps/lidarr";
    environmentFiles = [ config.sops.secrets."lidarr/env".path ];
    settings = {
      server = {
        port = 8686;
        bindaddress = "127.0.0.1";
      };
    };
  };

  systemd.services.lidarr.unitConfig.RequiresMountsFor = [ "/tank/apps/lidarr" "/tank/media" ];

  services.caddy.virtualHosts."lidarr.${domain}".extraConfig = ''
    tls internal
    reverse_proxy 127.0.0.1:8686
  '';
}
