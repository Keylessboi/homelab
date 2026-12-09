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
      };
    };
  };
}
