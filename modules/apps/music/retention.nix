# Download retention (owner policy 2026-12-09).
#  - Music torrents: handled by qBittorrent itself (qbittorrent.nix): after 14 days
#    of seeding the torrent AND its files are removed. Lidarr imports earlier via
#    hardlink on the same dataset, so the library copy is untouched.
#  - Soulseek: Lidarr/beets import with MOVE, so imported files do not remain. This
#    module sweeps what is left: leftovers older than the grace period (never
#    imported, junk, partial folders) and empty directories.
#
# LIMITS (document, not hidden): "imported" cannot be checked per file here. A
# soulseek download that Lidarr has not imported within the grace period is deleted
# too. Raise the grace period if imports are slow or manual.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.music.retention;
  dir = "/tank/media/downloads/soulseek";
in
{
  options.homelab.music.retention.soulseekGraceDays = lib.mkOption {
    type = lib.types.ints.positive;
    default = 7;
    description = "Delete files in the soulseek download dir untouched for this many days.";
  };

  config = {
    systemd.services.soulseek-cleanup = {
      description = "Remove stale soulseek downloads and empty directories";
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
        ${pkgs.findutils}/bin/find ${dir} -type f -mtime +${toString cfg.soulseekGraceDays} -delete
        ${pkgs.findutils}/bin/find ${dir} -mindepth 1 -type d -empty -mmin +60 -delete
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
