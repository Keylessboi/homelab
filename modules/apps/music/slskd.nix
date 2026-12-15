# slskd from nixpkgs (0.26.2, same as source), confined to the airvpn namespace,
# running as media. Soulseek downloads land in /tank/media/downloads/soulseek and are
# imported by MOVE (see retention.nix for the cleanup of anything left behind).
# The web UI is not published on a public hostname (it never was); use the host port 5030.
{ config, lib, ... }:
let
  cfg = config.homelab.music.slskd;
in
{
  # TEST 2026-12-15 (docs/slskr.md "Cutover and rollback"): false = the slskd unit is not defined at all, so it
  # cannot bind 6874 (slskr takes it). State (/srv/apps/slskd), sops secrets and tmpfiles stay untouched.
  options.homelab.music.slskd.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Run slskd. false = no slskd unit (the slskr trial owns the Soulseek port 6874); state and secrets are kept.";
  };

  config = lib.mkMerge [
  {
  # Group slskd: SLSKD_USERNAME / SLSKD_PASSWORD are the Soulseek network login (the old
  # cluster secret slskd/username,password); SLSKD_WEB_USERNAME / SLSKD_WEB_PASSWORD are the
  # web UI/API login Octo uses (copied from Octo's old settings); SLSKD_API_KEY.
  sops.secrets = lib.genAttrs [
    "slskd/SLSKD_USERNAME" "slskd/SLSKD_PASSWORD" "slskd/SLSKD_API_KEY"
    "slskd/SLSKD_WEB_USERNAME" "slskd/SLSKD_WEB_PASSWORD"
  ] (_: { });
  sops.templates."slskd.env" = {
    owner = "media";
    group = "media";
    restartUnits = lib.optional cfg.enable "slskd.service";
    content = ''
      SLSKD_USERNAME=${config.sops.placeholder."slskd/SLSKD_WEB_USERNAME"}
      SLSKD_PASSWORD=${config.sops.placeholder."slskd/SLSKD_WEB_PASSWORD"}
      SLSKD_API_KEY=${config.sops.placeholder."slskd/SLSKD_API_KEY"}
      SLSKD_SLSK_USERNAME=${config.sops.placeholder."slskd/SLSKD_USERNAME"}
      SLSKD_SLSK_PASSWORD=${config.sops.placeholder."slskd/SLSKD_PASSWORD"}
    '';
  };

  }
  (lib.mkIf cfg.enable {
  services.slskd = {
    enable = true;
    user = "media";
    group = "media";
    environmentFile = config.sops.templates."slskd.env".path;
    settings = {
      directories = {
        downloads = "/tank/media/downloads/soulseek";
        incomplete = "/srv/scratch/slskd-incomplete";
      };
      soulseek = {
        listen_port = 6874;
        description = "slskd";
        # From the old slskd.yml (the owner's pre-k8s timeouts): inactivity 10x the default keeps
        # slow peers and distributed-network parent connections from being dropped early.
        connection.timeout = { connect = 10000; inactivity = 150000; };
      };
      web.port = 5030;
      # Sharing the library is the usual Soulseek etiquette. Empty while the music migration is
      # active: the share scan of the bind-mounted old library keeps the web UI from coming up.
      shares = {
        directories = lib.optional (!config.homelab.music.migration.active) "/tank/media/library/music";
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
  })
  {

  systemd.tmpfiles.settings."10-slskd" = {
    # The restore left the media tree parents root:root 0700, so the media user could not even
    # traverse to /tank/media/downloads/soulseek. Own the (non-recursive) parents here.
    "/tank/media/downloads".d = { user = "media"; group = "media"; mode = "0775"; };
    "/tank/media/library".d = { user = "media"; group = "media"; mode = "0775"; };
    "/srv/apps/slskd".d = { user = "media"; group = "media"; mode = "0750"; };
    "/srv/scratch/slskd-incomplete".d = { user = "media"; group = "media"; mode = "0750"; };
    "/tank/media/downloads/soulseek".d = { user = "media"; group = "media"; mode = "0775"; };
  };
  }
  ];
}
