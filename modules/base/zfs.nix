{ config, lib, pkgs, ... }:
let
  zfs = "${config.boot.zfs.package}/bin/zfs";
in
{
  boot.supportedFilesystems = [ "zfs" ];
  # Cap ARC at 8 GiB so the apps keep ~16 GB of the 23 GB.
  boot.kernelParams = [ "zfs.zfs_arc_max=8589934592" ];
  boot.zfs.forceImportRoot = false;
  # Keys are never prompted for: tank's key comes from sops (see below).
  boot.zfs.requestEncryptionCredentials = false;

  # Data pool, natively encrypted (keyformat hex). Imported in stage 2.
  boot.zfs.extraPools = [ "tank" ];

  # Load tank's key between import and mount. sops-nix places the key during
  # activation, which runs before systemd starts these units.
  systemd.services.zfs-load-key-tank = {
    description = "Load ZFS encryption key for pool tank";
    after = [ "zfs-import-tank.service" ];
    requires = [ "zfs-import-tank.service" ];
    before = [ "zfs-mount.service" ];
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
        echo "tank key missing at /etc/zfs/keys/tank.key (sops-nix failed?)" >&2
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
      if ${config.boot.zfs.package}/bin/zpool status -P tank | grep -q -e "$dev" -e "$real"; then
        exit 0
      fi
      ${config.boot.zfs.package}/bin/zpool add tank cache "$dev"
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
      "rpool/postgres" = {
        useTemplate = [ "apps" ];
      };
      "tank/media" = {
        useTemplate = [ "bulk" ];
      };
    };
  };

  # Disk health. Notification hook is a stub: smartd only logs/walls for now.
  services.smartd = {
    enable = true;
    autodetect = true;
    notifications.wall.enable = true;
    # TODO: add notifications.mail or a custom -M exec hook when a channel exists.
  };
}
