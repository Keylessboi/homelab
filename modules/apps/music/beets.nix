# beets (nixpkgs python3Packages.beets 2.14.1, identical to the source image) as a
# package + timer job, replacing the source's cron `beets-import`.
# Inbox: /tank/media/downloads/beets-inbox ; library: /tank/media/library/music.
# `move: yes` means imported files leave the inbox (nothing is kept after import).
# TODO: source plugin list/config (config under /extra/nfs-csi/music/beets-config) was
# not read; copy its config.yaml over /tank/apps/beets/config.yaml and set
# `homelab.music.beets.useGeneratedConfig = false` once ported.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.music.beets;
  yaml = pkgs.formats.yaml { };
  generated = yaml.generate "beets-config.yaml" {
    directory = "/tank/media/library/music";
    library = "/tank/apps/beets/library.db";
    import = {
      move = true;
      write = true;
      quiet = true;
      quiet_fallback = "skip";
      incremental = false;
      log = "/tank/apps/beets/import.log";
    };
  };
  configFile = if cfg.useGeneratedConfig then generated else "/tank/apps/beets/config.yaml";
in
{
  options.homelab.music.beets.useGeneratedConfig = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Use the minimal config generated here instead of /tank/apps/beets/config.yaml.";
  };

  config = {
    environment.systemPackages = [ pkgs.beets ];

    systemd.tmpfiles.settings."10-beets" = {
      "/tank/apps/beets".d = { user = "media"; group = "media"; mode = "0755"; };
      "/tank/apps/beets/state".d = { user = "media"; group = "media"; mode = "0755"; };
      "/tank/media/downloads/beets-inbox".d = { user = "media"; group = "media"; mode = "0775"; };
    };

    systemd.services.beets-import = {
      description = "Import the beets inbox into the music library";
      unitConfig.RequiresMountsFor = [ "/tank/apps/beets" "/tank/media" ];
      # beets needs a writable settings directory (the media user has no home). Not /tank/apps/beets itself:
      # beets would also load the unused old config.yaml there.
      environment.BEETSDIR = "/tank/apps/beets/state";
      serviceConfig = {
        Type = "oneshot";
        User = "media";
        Group = "media";
        Nice = 10;
        IOSchedulingClass = "idle";
        # Skip quietly when the inbox is empty.
        ExecCondition = "${pkgs.findutils}/bin/find /tank/media/downloads/beets-inbox -mindepth 1 -print -quit";
        ExecStart = "${pkgs.beets}/bin/beet --config ${configFile} import -q /tank/media/downloads/beets-inbox";
      };
    };

    systemd.timers.beets-import = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*:0/30";
        Persistent = true;
        RandomizedDelaySec = "2m";
      };
    };
  };
}
