# Music library migration state (declarative). While `homelab.music.migration.active` is true:
#  - the old pool (`oldtank`) is imported read-only and its music is bind-mounted READ-ONLY over
#    /tank/media/library/music (music-migration-mounts), while the real library is copied from it
#    in the background onto tank/media (music-migration-rsync, resumable, marker on success);
#  - everything that writes into the library (or acts on it) is not started by boot or switch
#    (wantedBy = [ ]); start them by hand only after the cutover;
#  - slskd shares stay empty (see slskd.nix).
# Cutover procedure: docs/music-cutover.md. The units never unmount anything on stop or
# rebuild: the mounts are only removed by the cutover (or a reboot, after which the mounts
# unit recreates them while `active` is still true).
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.music.migration;

  oldGuid = "2270423588053359763";
  oldName = "oldtank";
  oldAltroot = "/oldtank";
  oldKey = "/etc/zfs/keys/oldtank.key";
  musicSrc = "${oldAltroot}/extra/nfs-csi/data/media/music";
  musicDst = "/tank/media/library/music";
  mediaReal = "/mnt/tank-media-real";
  musicReal = "${mediaReal}/library/music";
  mediaUid = "1000";
  mediaGid = "1001";
  marker = "/var/lib/music-migration/copy-complete";
  rsyncLog = "/root/music-rsync.log";

  zfs = "${config.boot.zfs.package}/bin/zfs";
  zpool = "${config.boot.zfs.package}/bin/zpool";
  tools = lib.makeBinPath [ pkgs.util-linux pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.gawk pkgs.rsync ];

  mountsScript = pkgs.writeShellScript "music-migration-mounts" ''
    set -eu
    export PATH=${tools}
    log() { echo "music-migration-mounts: $*"; }

    # 1. old pool: read-only, altroot /oldtank, no mounting yet (-N)
    if ! ${zpool} list -H -o name | grep -qx ${oldName}; then
      if [ "$(${zpool} get -H -o value guid tank 2>/dev/null)" = "${oldGuid}" ]; then
        echo "old pool is imported as tank" >&2; exit 1
      fi
      ${zpool} import -f -N -o readonly=on -R ${oldAltroot} ${oldGuid} ${oldName}
    fi
    [ -s ${oldKey} ] || { echo "${oldKey} missing" >&2; exit 1; }

    # 2. keys (per encryption root, always with -L: the pool's own keylocation is stale)
    for r in $(${zfs} list -H -r -o encryptionroot,keystatus ${oldName} | awk '$2=="unavailable"{print $1}' | sort -u); do
      ${zfs} load-key -L file://${oldKey} "$r"
    done

    # 3. mount the datasets
    ${zfs} list -H -r -t filesystem -o name,mounted,canmount,mountpoint,keystatus ${oldName} |
    while IFS="$(printf '\t')" read -r name mounted canmount mp ks; do
      [ "$mounted" = yes ] && continue
      [ "$canmount" = on ] || continue
      case "$mp" in none|legacy|-) continue ;; esac
      [ "$ks" = unavailable ] && continue
      ${zfs} mount "$name" || log "could not mount $name"
    done

    # 4. real directory of tank/media, never overlaid. / is a shared mount: make-private is
    # what keeps the music overlay below from propagating into it.
    [ -d ${musicSrc} ] && [ -n "$(find ${musicSrc} -mindepth 1 -maxdepth 1 -print -quit)" ] \
      || { echo "old music source ${musicSrc} missing or empty" >&2; exit 1; }
    mkdir -p ${mediaReal}
    findmnt -rn -M ${mediaReal} >/dev/null || mount --bind /tank/media ${mediaReal}
    mount --make-private ${mediaReal}
    if findmnt -rn -M ${musicReal} >/dev/null; then umount ${musicReal}; fi
    install -d -o ${mediaUid} -g ${mediaGid} -m 0775 ${musicReal}
    [ "$(findmnt -rn -T ${musicReal} -o SOURCE)" = "$(findmnt -rn -M /tank/media -o SOURCE)" ] \
      || { echo "${musicReal} is not on tank/media" >&2; exit 1; }

    # 5. old music read-only over the library path
    if findmnt -rn -M ${musicDst} >/dev/null; then
      log "${musicDst} already overlaid"
    else
      mount --bind ${musicSrc} ${musicDst}
      mount -o remount,bind,ro ${musicDst}
    fi
    findmnt -rn -M ${musicDst} -o TARGET,SOURCE,OPTIONS
  '';

  rsyncScript = pkgs.writeShellScript "music-migration-rsync" ''
    set -eu
    export PATH=${tools}
    findmnt -rn -M ${mediaReal} >/dev/null || { echo "${mediaReal} not mounted" >&2; exit 1; }
    [ -d ${musicSrc} ] && [ -n "$(find ${musicSrc} -mindepth 1 -maxdepth 1 -print -quit)" ] \
      || { echo "source ${musicSrc} missing/empty" >&2; exit 1; }
    [ "$(findmnt -rn -T ${musicReal} -o SOURCE)" = "$(findmnt -rn -M /tank/media -o SOURCE)" ] \
      || { echo "dest ${musicReal} is not on tank/media" >&2; exit 1; }
    # No --delete (apps are reading); --chown forces media regardless of the old gid.
    rsync -aHAX --numeric-ids --chown=${mediaUid}:${mediaGid} --partial --partial-dir=.rsync-partial \
      --info=stats2 --log-file=${rsyncLog} ${musicSrc}/ ${musicReal}/
    install -d /var/lib/music-migration
    date -u +%FT%TZ > ${marker}
    echo "music copy pass finished OK; marker written"
  '';

  # Octo stays up during the migration: its /music (download target) points at the real new
  # library on tank (the copy has no --delete, so new downloads survive), while octo-sonic and
  # Navidrome keep reading the read-only overlay. New downloads show up in Navidrome after the cutover.
  # Library writers (or jobs that act on the library): not started while migrating.
  writerServices = [
    "podman-cellarr" "podman-cellarr-sidecar" "podman-lidarr-downloader"
  ] ++ lib.optional config.homelab.music.custom.applemusic-decryptor.enable "podman-applemusic-decryptor";
  writerTimers = [
    "beets-import" "lidarr-slskd-stale-reaper" "qbit-stalled-reaper" "seed-reaper"
    "qbit-dead-pruner" "qbit-protected-forcestart"
  ];
in
{
  options.homelab.music.migration.active = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      The music library is still being migrated from the old pool: overlay it read-only, copy it in
      the background, keep the library writers off and the slskd shares empty. Set to false at the
      cutover (docs/music-cutover.md).
    '';
  };

  config = lib.mkIf cfg.active {
    systemd.services = {
      music-migration-mounts = {
        description = "Old pool import and read-only music overlay (migration)";
        wantedBy = [ "multi-user.target" ];
        after = [ "zfs-import-tank.service" "zfs-load-key-tank.service" "zfs-mount.service" ];
        wants = [ "zfs-mount.service" ];
        before = [ "navidrome.service" "slskd.service" ];
        unitConfig.RequiresMountsFor = [ "/tank/media" ];
        # Never unmount or re-run just because the unit file changed.
        restartIfChanged = false;
        stopIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = mountsScript;
        };
      };

      music-migration-rsync = {
        description = "Copy the music library from the old pool (resumable, low priority)";
        wantedBy = [ "multi-user.target" ];
        requires = [ "music-migration-mounts.service" ];
        after = [ "music-migration-mounts.service" ];
        restartIfChanged = false;
        stopIfChanged = false;
        unitConfig = {
          ConditionPathExists = "!${marker}";
          StartLimitIntervalSec = 0;
        };
        serviceConfig = {
          Type = "simple";
          ExecStart = rsyncScript;
          Restart = "on-failure";
          RestartSec = 120;
          Nice = 15;
          IOSchedulingClass = "idle";
          StateDirectory = "music-migration";
        };
      };
    } // lib.genAttrs writerServices (_: { wantedBy = lib.mkForce [ ]; })
      // lib.genAttrs [ "podman-octo" "podman-octo-sonic" ] (_: {
        after = [ "music-migration-mounts.service" ];
        requires = [ "music-migration-mounts.service" ];
      });

    virtualisation.oci-containers.containers.octo.volumes = lib.mkForce [
      "${musicReal}:/music"
      "/tank/media:/data"
      "/srv/apps/octo/config:/app/config"
    ];

    systemd.timers = lib.genAttrs writerTimers (_: { wantedBy = lib.mkForce [ ]; });
  };
}
