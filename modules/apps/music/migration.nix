# Music library migration state (declarative). While `homelab.music.migration.active` is true:
#  - the old pool (`oldtank`) is imported read-only and its music is bind-mounted READ-ONLY over
#    /tank/media/library/music (music-migration-mounts), while the new library is built from it in
#    the background (music-migration-transcode: lossless stereo -> Opus VBR 192, everything else
#    copied; resumable, marker on success) into its own dataset tank/media/music, mounted at the
#    staging path until the cutover (modules/apps/music/opus.nix, docs/music-opus.md);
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
  musicReal = "${mediaReal}/library/music";   # the plain directory (partial FLAC copy, deleted at the cutover)
  mediaUid = "1000";
  mediaGid = "1001";
  marker = "/var/lib/music-migration/transcode-complete";
  staging = config.homelab.music.opus.stagingMount;

  zfs = "${config.boot.zfs.package}/bin/zfs";
  zpool = "${config.boot.zfs.package}/bin/zpool";
  tools = lib.makeBinPath [ pkgs.util-linux pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.gawk ];

  mountsScript = pkgs.writeShellScript "music-migration-mounts" ''
    set -eu
    export PATH=${tools}
    log() { echo "music-migration-mounts: $*"; }

    # 1. old pool: read-only, altroot /oldtank, no mounting yet (-N)
    if ! ${zpool} list -H -o name | grep -qx ${oldName}; then
      if [ "$(${zpool} get -H -o value guid tank 2>/dev/null)" = "${oldGuid}" ]; then
        echo "old pool is imported as tank" >&2; exit 1
      fi
      # The old pool's SAS drives can come up stopped ("not ready, initializing command required"):
      # 2026-12-12 the boot import failed with "one or more devices is currently unavailable".
      # START UNIT is a plain spin-up (no write); then retry the import for up to 3 minutes.
      for d in /dev/disk/by-id/wwn-*; do
        case "$d" in *-part*) continue ;; esac
        if ! ${pkgs.sg3_utils}/bin/sg_turs "$d" >/dev/null 2>&1; then
          log "spinning up a stopped disk ($(basename "$(readlink -f "$d")"))"
          ${pkgs.sg3_utils}/bin/sg_start --start "$d" || true
        fi
      done
      n=0
      until ${zpool} import -f -N -o readonly=on -R ${oldAltroot} ${oldGuid} ${oldName}; do
        n=$((n + 1))
        [ "$n" -ge 18 ] && { echo "old pool import failed after $n tries" >&2; exit 1; }
        log "import attempt $n failed; retrying in 10 s"
        sleep 10
      done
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

  # Octo stays up during the migration: its /music (download target) points at the new Opus dataset
  # on its staging mount (the transcode never deletes, so new downloads survive and are converted by
  # music-opus-convert), while octo-sonic and Navidrome keep reading the read-only overlay. New
  # downloads show up in Navidrome after the cutover.
  # Library writers (or jobs that act on the library): not started while migrating.
  writerServices = [
    "podman-cellarr" "podman-cellarr-sidecar" "podman-lidarr-downloader"
  ] ++ lib.optional config.homelab.music.custom.applemusic-decryptor.enable "podman-applemusic-decryptor";
  writerTimers = [
    "beets-import" "lidarr-slskd-stale-reaper" "qbit-stalled-reaper" "seed-reaper" "music-import-ledger"
    "qbit-dead-pruner" "qbit-protected-forcestart" "lidarr-search-sniper"
  ];
in
{
  options.homelab.music.migration.active = lib.mkOption {
    type = lib.types.bool;
    default = false;   # cutover done 2026-12-25
    description = ''
      The music library is still being migrated from the old pool: overlay it read-only, copy it in
      the background (into its own dataset), keep the library writers off and the slskd shares empty. Set to false at the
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

      music-migration-transcode = {
        description = "Build the Opus library from the old pool (lossless -> Opus VBR 192, resumable, idle priority)";
        wantedBy = [ "multi-user.target" ];
        requires = [ "music-migration-mounts.service" "music-dataset.service" ];
        after = [ "music-migration-mounts.service" "music-dataset.service" ];
        # A deploy must never stop, restart or double-start the run: systemd keeps one instance,
        # the marker stops it from starting again once finished, music-opus holds a flock as well.
        restartIfChanged = false;
        stopIfChanged = false;
        unitConfig = {
          ConditionPathExists = "!${marker}";
          ConditionPathIsMountPoint = staging;
          StartLimitIntervalSec = 0;
        };
        serviceConfig = {
          Type = "simple";
          ExecStart = "${config.homelab.music.opus.package}/bin/music-opus mirror ${musicSrc} ${staging} --workers ${toString config.homelab.music.opus.workers}";
          Restart = "on-failure";
          RestartSec = 120;
          Nice = 19;
          IOSchedulingClass = "idle";
          CPUSchedulingPolicy = "batch";
          MemoryMax = "6G";
          StateDirectory = [ "music-migration" "music-opus" ];
        };
      };
    } // lib.genAttrs writerServices (_: { wantedBy = lib.mkForce [ ]; })
      // lib.genAttrs [ "podman-octo" "podman-octo-sonic" ] (_: {
        after = [ "music-migration-mounts.service" "music-dataset.service" ];
        requires = [ "music-migration-mounts.service" "music-dataset.service" ];
      })
      // lib.optionalAttrs config.homelab.music.mornye.enable {
        podman-mornye = {
          after = [ "music-migration-mounts.service" "music-dataset.service" ];
          requires = [ "music-migration-mounts.service" "music-dataset.service" ];
        };
      };

    virtualisation.oci-containers.containers = {
      octo.volumes = lib.mkForce [
        "${staging}:/music"
        "/tank/media:/data"
        "/srv/apps/octo/config:/app/config"
      ];
    } // lib.optionalAttrs config.homelab.music.mornye.enable {
      mornye.volumes = lib.mkForce [
        "${staging}:/music"
        "/srv/apps/mornye/data:/data"
      ];
    };

    systemd.timers = lib.genAttrs writerTimers (_: { wantedBy = lib.mkForce [ ]; });
  };
}
