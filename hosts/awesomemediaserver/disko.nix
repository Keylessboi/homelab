# NVMe layout: 1 GiB ESP + LUKS2 "cryptroot" containing ZFS pool "rpool".
# The data pool "tank" is NOT managed here (imported via boot.zfs.extraPools).
#
# The device path below is a placeholder (real by-id names contain the disk
# serial and must not be committed). At install time edit it locally; see
# docs/install.md. After install it does not matter: the running system mounts
# by partlabel / pool name, not by this path.
let
  nvme = "/dev/disk/by-id/nvme-REPLACE_ME";
in
{
  disko.devices = {
    disk.nvme = {
      type = "disk";
      device = nvme;
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            size = "1G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
          # Raw partition for tank's L2ARC (read cache). Data from tank's
          # encrypted datasets stays encrypted in L2ARC, so no LUKS needed.
          # Attached by zfs-l2arc-tank.service (modules/base/zfs.nix).
          l2arc = {
            size = "128G";
          };
          luks = {
            size = "100%";
            content = {
              type = "luks";
              name = "cryptroot";
              # Only read by disko at format time (never enters the Nix store).
              passwordFile = "/tmp/cryptroot.pass";
              settings = {
                allowDiscards = true;
                # TPM2 unlock after `systemd-cryptenroll`; falls back to the
                # passphrase slot if no TPM token is enrolled or PCRs changed.
                crypttabExtraOpts = [ "tpm2-device=auto" ];
              };
              content = {
                type = "zfs";
                pool = "rpool";
              };
            };
          };
        };
      };
    };

    zpool.rpool = {
      type = "zpool";
      options = {
        ashift = "12";
        autotrim = "on";
      };
      rootFsOptions = {
        compression = "zstd";
        acltype = "posixacl";
        xattr = "sa";
        atime = "off";
        canmount = "off";
        mountpoint = "none";
      };

      datasets = {
        root = {
          type = "zfs_fs";
          mountpoint = "/";
        };
        nix = {
          type = "zfs_fs";
          mountpoint = "/nix";
        };
        var = {
          type = "zfs_fs";
          mountpoint = "/var";
        };
        home = {
          type = "zfs_fs";
          mountpoint = "/home";
        };
        postgres = {
          type = "zfs_fs";
          mountpoint = "/var/lib/postgresql";
          options.recordsize = "16K";
        };
        # Hot, small, random-I/O app state (see docs/storage.md). Snapshotted by
        # sanoid and replicated hourly to tank/replicas/rpool by syncoid.
        apps = {
          type = "zfs_fs";
          mountpoint = "/srv/apps";
          options.recordsize = "16K";
        };
        "apps/immich-cache" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/immich-cache";
        };
        "apps/notesnook-mongo" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/notesnook-mongo";
        };
        "apps/navidrome" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/navidrome";
        };
        "apps/cellarr" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/cellarr";
        };
        "apps/octo" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/octo";
        };
        "apps/qbittorrent" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/qbittorrent";
        };
        "apps/slskd" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/slskd";
        };
        "apps/qui" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/qui";
        };
        "apps/authentik" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/authentik";
        };
        "apps/vaultwarden" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/vaultwarden";
        };
        "apps/crowdsec" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/crowdsec";
        };
        "apps/caddy" = {
          type = "zfs_fs";
          mountpoint = "/srv/apps/caddy";
        };
        # In-progress downloads (qBittorrent temp path, slskd incomplete). Large
        # sequential writes, disposable: not snapshotted, not replicated.
        scratch = {
          type = "zfs_fs";
          mountpoint = "/srv/scratch";
          options.recordsize = "1M";
        };
      };
    };
  };
}
