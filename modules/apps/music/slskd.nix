# slskd from nixpkgs (0.26.2, same as source), confined to the airvpn namespace,
# running as media. Soulseek downloads land in /tank/media/downloads/soulseek and are
# imported by MOVE (see retention.nix for the cleanup of anything left behind).
# The web UI is not published on a public hostname (it never was); use the host port 5030.
{ config, lib, ... }:
{
  # Expected variables (names only): SLSKD_SLSK_USERNAME, SLSKD_SLSK_PASSWORD,
  # SLSKD_USERNAME, SLSKD_PASSWORD, SLSKD_API_KEY (if Lidarr/octo use the API).
  sops.secrets."slskd/env" = {
    owner = "root";
    mode = "0400";
  };

  services.slskd = {
    enable = true;
    user = "media";
    group = "media";
    environmentFile = config.sops.secrets."slskd/env".path;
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
