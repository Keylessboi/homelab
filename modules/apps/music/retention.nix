# Download retention (owner policy 2026-12-09).
#  - Music torrents: seed-reaper timer (reapers.nix): torrent + files are removed only after
#    import (in the import ledger, written by music-import-ledger from cellarr's history, or every
#    file hardlinked into the library) AND 14 days of seeding (30 days on
#    protected trackers). qBittorrent's own global share limit is off (qbittorrent.nix).
#  - Soulseek: files are removed once imported. The lidarr-slskd-stale-reaper only prunes
#    never-started queue entries, so it does NOT do this; the cleanup below does, import-aware:
#      * a file whose inode is also in the library (link count > 1, i.e. imported by hardlink)
#        is deleted after `importedGraceHours` (default 6);
#      * imports done as MOVE leave nothing behind, empty directories are removed;
#      * a file that is still a single link (NOT imported, or imported by copy) is kept until
#        `unimportedGraceDays` (default 30; null keeps it forever) so failed or manual imports
#        are not lost, while junk cannot pile up unbounded.
#    LIMIT: an import done as a COPY (new inode) is indistinguishable from "not imported" and
#    is only removed by the unimportedGraceDays fallback. Keep Lidarr/cellarr on hardlink or move.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.music.retention;
  dir = "/tank/media/downloads/soulseek";
  find = "${pkgs.findutils}/bin/find";
in
{
  options.homelab.music.retention = {
    importedGraceHours = lib.mkOption {
      type = lib.types.ints.positive;
      default = 6;
      description = "Delete soulseek download files that are also hardlinked into the library after this many hours.";
    };
    unimportedGraceDays = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = 30;
      description = "Fallback: delete never-imported soulseek files untouched for this many days (null = keep forever).";
    };
  };

  config = {
    systemd.services.soulseek-cleanup = {
      description = "Remove imported soulseek downloads and empty directories";
      unitConfig.RequiresMountsFor = [ "/tank/media" ];
      serviceConfig = {
        Type = "oneshot";
        User = "media";
        Group = "media";
        Nice = 15;
        IOSchedulingClass = "idle";
        ReadWritePaths = [ dir ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
      script = ''
        set -eu
        [ -d ${dir} ] || exit 0
        # Imported (hardlinked into the library): the library keeps the data, drop this copy.
        ${find} ${dir} -mindepth 1 -type f -not -path "${dir}/incomplete/*" -links +1 \
          -mmin +${toString (cfg.importedGraceHours * 60)} -delete
      '' + lib.optionalString (cfg.unimportedGraceDays != null) ''
        # Fallback for files that never got imported.
        ${find} ${dir} -mindepth 1 -type f -not -path "${dir}/incomplete/*" \
          -mtime +${toString cfg.unimportedGraceDays} -delete
      '' + ''
        ${find} ${dir} -mindepth 1 -type d -empty -not -path "${dir}/incomplete" -not -path "${dir}/incomplete/*" -mmin +60 -delete
      '';
    };

    systemd.timers.soulseek-cleanup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 04:30:00";
        Persistent = true;
      };
    };
  };
}
