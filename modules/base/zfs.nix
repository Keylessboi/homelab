{ config, lib, pkgs, ... }:
let
  zfs = "${config.boot.zfs.package}/bin/zfs";
in
{
  boot.supportedFilesystems = [ "zfs" ];
  # Cap ARC at 8 GiB so the apps keep ~16 GB of the 23 GB.
  boot.kernelParams = [ "zfs.zfs_arc_max=8589934592" ];
  # Headless install: rpool is created by the installer environment (a different hostid) and
  # exported before reboot; -f makes the first boot work even if that export did not happen.
  # Safe: rpool is a single local device. tank was created on another OS (other hostid), so
  # extraPools also need -f the first time. A failed import never blocks boot: only
  # zfs-import-tank (and units that need /tank) fail.
  boot.zfs.forceImportRoot = true;
  boot.zfs.forceImportAll = true;
  # Keys are never prompted for: tank's key is a local root-only file (below).
  boot.zfs.requestEncryptionCredentials = false;

  # Data pool, natively encrypted (keyformat hex). Imported in stage 2.
  boot.zfs.extraPools = [ "tank" ];

  # Every SCSI/SAS disk must be spinning before any pool imports. A SAS disk that was stopped
  # (homelab-spindown-idle, a warm reboot that kept it stopped) does not start by itself: it answers
  # "not ready, initializing command required" and the import fails with "devices unavailable"
  # (2026-12-12, the old pool). START UNIT only spins the disk up; it writes nothing. Afterwards
  # udev re-reads the disk so its labels (zfs_member) are known to the spindown job.
  systemd.services.homelab-disks-ready = {
    description = "Spin up stopped SCSI/SAS disks before the pools import";
    unitConfig.DefaultDependencies = false;
    after = [ "systemd-udev-settle.service" "systemd-udevd.service" ];
    before = [ "zfs-import-tank.service" "zfs-import.target" "music-migration-mounts.service" "shutdown.target" ];
    conflicts = [ "shutdown.target" ];
    wantedBy = [ "zfs-import.target" "zfs-import-tank.service" ];
    path = with pkgs; [ sg3_utils coreutils systemd ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "5min";
    };
    script = ''
      export PATH=${lib.makeBinPath (with pkgs; [ sg3_utils coreutils systemd ])}
      started=()
      for sys in /sys/block/sd*; do
        [ -e "$sys/device/inquiry" ] || continue
        name=''${sys##*/}
        sg_turs "/dev/$name" >/dev/null 2>&1 && continue
        echo "$name not ready: START UNIT"
        sg_start --start "/dev/$name" || echo "$name: START UNIT failed" >&2
        started+=("$name")
      done
      failed=0
      for name in "''${started[@]}"; do
        ok=0
        for _ in $(seq 1 60); do
          if sg_turs "/dev/$name" >/dev/null 2>&1; then ok=1; break; fi
          sleep 2
        done
        if [ "$ok" = 1 ]; then
          echo "$name ready"
          udevadm trigger --action=change "/dev/$name"
        else
          echo "$name still not ready after 120 s" >&2
          failed=$((failed + 1))
        fi
      done
      udevadm settle --timeout=30 || true
      echo "HOMELAB_RESULT failed=$failed started=''${#started[@]}"
      # A failure here does not block the imports (Wants, not Requires) but shows as a failed unit.
      [ "$failed" -eq 0 ]
    '';
  };

  # Load tank's key between import and mount. The key is /etc/zfs/keys/tank.key, a local
  # root-only file (0400) restored by the owner from the offline copy. It is deliberately
  # not from the secrets file (sops-nix): the pool must unlock without it.
  systemd.services.zfs-load-key-tank = {
    description = "Load ZFS encryption key for pool tank";
    after = [ "zfs-import-tank.service" ];
    requires = [ "zfs-import-tank.service" ];
    before = [ "zfs-mount.service" "shutdown.target" ];
    conflicts = [ "shutdown.target" ];
    # Like the NixOS zfs-import-* units: without this the unit is ordered after basic.target,
    # which is after local-fs.target, which zfs-mount.service is before -> ordering cycle, and
    # systemd drops zfs-mount at boot (tank's datasets stay unmounted).
    unitConfig.DefaultDependencies = false;
    wantedBy = [
      "zfs-mount.service"
      "multi-user.target"
    ];
    unitConfig.RequiresMountsFor = [ "/etc" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      if [ "$(${zfs} get -H -o value keystatus tank)" = "available" ]; then
        exit 0
      fi
      if [ ! -s /etc/zfs/keys/tank.key ]; then
        echo "tank key missing at /etc/zfs/keys/tank.key (restore it from the offline copy)" >&2
        exit 1
      fi
      ${zfs} load-key tank
    '';
  };

  # NVMe read cache (L2ARC) for tank, persistent across reboots (OpenZFS 2.x
  # rebuilds it at import). Idempotent: adds the partition only if missing.
  # No SLOG: nothing writes sync-heavy to tank now (no NFS; Postgres is on rpool).
  systemd.services.zfs-l2arc-tank = {
    description = "Attach NVMe L2ARC to pool tank";
    after = [ "zfs-import-tank.service" ];
    requires = [ "zfs-import-tank.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      dev=/dev/disk/by-partlabel/disk-nvme-l2arc
      [ -e "$dev" ] || { echo "no L2ARC partition"; exit 0; }
      real=$(readlink -f "$dev")
      # The pool may list the cache under any alias (by-id, by-partlabel, /dev/nvme...): compare
      # resolved paths, otherwise a re-add fails with "part of pool tank".
      for p in $(${config.boot.zfs.package}/bin/zpool status -P tank | grep -oE '/dev/[^[:space:]]+'); do
        [ "$(readlink -f "$p")" = "$real" ] && exit 0
      done
      ${config.boot.zfs.package}/bin/zpool add tank cache "$dev"
    '';
  };

  # Dataset properties that must hold on every boot, not only at creation (the pool is not
  # created by this repo). Idempotent: only sets a value that differs.
  # tank/media: cache metadata only in L2ARC. Streaming and seeding are single-touch reads; the
  # audit (2026-12-10) measured 887 GB written to the cache vs 336 MB served in ~5 h (2% hits).
  # Children (tank/media/music, ...) inherit it; `inherit -r` drops any local override below.
  systemd.services.zfs-dataset-properties = {
    description = "Enforce ZFS dataset properties (L2ARC policy)";
    after = [ "zfs-load-key-tank.service" "zfs-mount.service" ];
    requires = [ "zfs-load-key-tank.service" ];
    restartTriggers = [ "secondarycache-v2" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${zfs} list -H tank/media >/dev/null 2>&1 || exit 0
      [ "$(${zfs} get -H -o value secondarycache tank/media)" = "metadata" ] \
        || ${zfs} set secondarycache=metadata tank/media
      # Children (e.g. tank/media/music) inherit it. `zfs inherit -r tank/media` would also
      # reset tank/media itself to the default, so only the descendants are reset.
      ${zfs} list -H -o name -r tank/media | tail -n +2 | while read -r ds; do
        ${zfs} inherit secondarycache "$ds"
      done
      ${zfs} get -H -o name,value -r secondarycache tank/media
    '';
  };

  systemd.tmpfiles.rules = [ "d /etc/zfs/keys 0700 root root -" ];

  services.zfs.autoScrub = {
    enable = true;
    interval = "monthly";
  };
  services.zfs.trim.enable = true;

  services.zfs.zed = {
    # Stub: mail is not configured yet. Wire ZED_EMAIL_* (or a webhook hook in
    # /etc/zfs/zed.d) here once a notification channel exists.
    enableMail = false;
    settings = {
      ZED_NOTIFY_VERBOSE = true;
      ZED_SCRUB_AFTER_RESILVER = true;
    };
  };

  services.sanoid = {
    enable = true;
    templates = {
      apps = {
        hourly = 24;
        daily = 30;
        monthly = 6;
        autosnap = true;
        autoprune = true;
      };
      # NVMe app state (rpool has no redundancy): hourly snapshots, replicated by syncoid.
      nvme = {
        hourly = 24;
        daily = 14;
        monthly = 0;
        autosnap = true;
        autoprune = true;
      };
      # Replicas on tank receive their snapshots from syncoid; only prune them here.
      replica = {
        hourly = 24;
        daily = 14;
        monthly = 0;
        autosnap = false;
        autoprune = true;
      };
      bulk = {
        hourly = 0;
        daily = 7;
        monthly = 0;
        autosnap = true;
        autoprune = true;
      };
    };
    datasets = {
      "tank/apps" = {
        useTemplate = [ "apps" ];
        recursive = true;
      };
      "rpool/apps" = {
        useTemplate = [ "nvme" ];
        recursive = true;
      };
      "rpool/postgres" = {
        useTemplate = [ "apps" ];
      };
      "tank/replicas/rpool" = {
        useTemplate = [ "replica" ];
        recursive = true;
      };
      "tank/media" = {
        useTemplate = [ "bulk" ];
      };
    };
  };

  # Hourly local replication of the NVMe (single device, no redundancy) to tank, which is
  # mirrored and natively encrypted: the received datasets inherit tank's encryption.
  # Plain (non-raw) send because rpool itself is not ZFS-encrypted. Received with -u and
  # under a mountpoint=none parent so replicas never mount over /srv/apps or /var/lib.
  # rpool/scratch is deliberately not replicated. Restore: docs/storage.md.
  services.syncoid = {
    enable = true;
    interval = "hourly";
    # Module default plus destroy, so syncoid can prune its own sync snapshots on the target.
    localTargetAllow = [ "change-key" "compression" "create" "mount" "mountpoint" "receive" "rollback" "destroy" ];
    commands = {
      "rpool/apps" = {
        target = "tank/replicas/rpool/apps";
        recursive = true;
        # immich-cache is regenerable thumbnails/transcodes (77 GB on the replica). syncoid
        # 2.3.0: --exclude-datasets=REGEX (matched against dataset names, repeatable).
        extraArgs = [ "--exclude-datasets=^rpool/apps/immich-cache$" ];
        recvOptions = "u";
      };
      "rpool/postgres" = {
        target = "tank/replicas/rpool/postgres";
        recursive = true;
        recvOptions = "u";
      };
    };
  };

  # Parent datasets for the replicas (tank must be unlocked first).
  systemd.services.zfs-replicas-parent = {
    description = "Create tank/replicas/rpool for syncoid";
    after = [ "zfs-load-key-tank.service" "zfs-mount.service" ];
    requires = [ "zfs-load-key-tank.service" ];
    restartTriggers = [ "secondarycache-v2" ];
    before = [ "syncoid-rpool-apps.service" "syncoid-rpool-postgres.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${zfs} list -H tank/replicas >/dev/null 2>&1 \
        || ${zfs} create -o mountpoint=none -o canmount=off tank/replicas
      ${zfs} list -H tank/replicas/rpool >/dev/null 2>&1 \
        || ${zfs} create -o mountpoint=none -o canmount=off tank/replicas/rpool
      # Pre-create the receive parents so syncoid's delegation (zfs allow on the dataset,
      # run before each sync) always lands on an existing dataset, not just the grandparent.
      ${zfs} list -H tank/replicas/rpool/apps >/dev/null 2>&1 \
        || ${zfs} create -o mountpoint=none -o canmount=off tank/replicas/rpool/apps
      ${zfs} list -H tank/replicas/rpool/postgres >/dev/null 2>&1 \
        || ${zfs} create -o mountpoint=none -o canmount=off tank/replicas/rpool/postgres
    '';
  };
  # The zfs allow/unallow in ExecStartPre/ExecStopPost wait for a txg sync on tank. Under heavy
  # tank I/O (sanoid prune, transcode, big writes) that took > 90 s once and the unit failed in
  # stop-post although the send had succeeded; give the hooks room instead of the 90 s default.
  systemd.services.syncoid-rpool-apps = {
    after = [ "zfs-replicas-parent.service" ];
    requires = [ "zfs-replicas-parent.service" ];
    serviceConfig.TimeoutStartSec = "10min";
    serviceConfig.TimeoutStopSec = "10min";
  };
  systemd.services.syncoid-rpool-postgres = {
    after = [ "zfs-replicas-parent.service" ];
    requires = [ "zfs-replicas-parent.service" ];
    serviceConfig.TimeoutStartSec = "10min";
    serviceConfig.TimeoutStopSec = "10min";
  };

  # Disk health. Notification hook is a stub: smartd only logs/walls for now.
  services.smartd = {
    enable = true;
    autodetect = true;
    notifications.wall.enable = true;
    # TODO: add notifications.mail or a custom -M exec hook when a channel exists.
  };
}
