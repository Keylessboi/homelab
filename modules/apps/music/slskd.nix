# slskd from nixpkgs (0.26.2, same as source), confined to the airvpn namespace,
# running as media. Soulseek downloads land in /tank/media/downloads/soulseek and are
# imported by MOVE (see retention.nix for the cleanup of anything left behind).
# The web UI is not published on a public hostname (it never was); use the host port 5030.
{ config, lib, ... }:
{
  # Doppler keys SLSKD_USERNAME, SLSKD_PASSWORD, SLSKD_API_KEY (slskd DopplerSecret) and
  # SOULSEEK_USERNAME / SOULSEEK_PASSWORD (to add: the Soulseek network login).
  homelab.doppler.secrets."slskd.env" = {
    keys = [ "SLSKD_USERNAME" "SLSKD_PASSWORD" "SLSKD_API_KEY" "SOULSEEK_USERNAME" "SOULSEEK_PASSWORD" ];
    rename = {
      SOULSEEK_USERNAME = "SLSKD_SLSK_USERNAME";
      SOULSEEK_PASSWORD = "SLSKD_SLSK_PASSWORD";
    };
  };
  homelab.doppler.consumers = [ "slskd" ];

  services.slskd = {
    enable = true;
    user = "media";
    group = "media";
    environmentFile = config.homelab.doppler.secrets."slskd.env".path;
    settings = {
      directories = {
        downloads = "/tank/media/downloads/soulseek";
        incomplete = "/srv/scratch/slskd-incomplete";
      };
      soulseek = {
        listen_port = 6874;
        description = "slskd";
      };
      web.port = 5030;
      # Sharing the library is the usual Soulseek etiquette; adjust or empty it out.
      shares = {
        directories = [ "/tank/media/library/music" ];
        filters = [ ];
      };
      flags.force_share_scan = false;
      rooms = [ ];
      remote_file_management = false;
    };
  };

  # The module hard-codes StateDirectory=slskd (/var/lib/slskd); keep app state on the NVMe (rpool/apps/slskd).
  systemd.services.slskd = {
    vpnConfinement = {
      enable = true;
      vpnNamespace = "airvpn";
    };
    serviceConfig = {
      BindPaths = [ "/srv/apps/slskd:/var/lib/slskd" ];
      ReadWritePaths = [ "/srv/apps/slskd" "/srv/scratch/slskd-incomplete" ];
    };
    unitConfig.RequiresMountsFor = [ "/srv/apps/slskd" "/srv/scratch" "/tank/media" ];
  };

  systemd.tmpfiles.settings."10-slskd" = {
    "/srv/apps/slskd".d = { user = "media"; group = "media"; mode = "0750"; };
    "/srv/scratch/slskd-incomplete".d = { user = "media"; group = "media"; mode = "0750"; };
    "/tank/media/downloads/soulseek".d = { user = "media"; group = "media"; mode = "0775"; };
  };
}
