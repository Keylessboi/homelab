# Resource savings from the 2026-12-10 audit: coredump cap, CPU energy preference (with a hook
# for a gaming mode), unused radios. L2ARC policy and syncoid exclusions live in zfs.nix.
{ config, lib, pkgs, ... }:
let
  # Spin down rotational whole disks that nothing uses: not in an imported zpool (resolved
  # through by-id/mapper links to the parent disk), no mounted/swap/active-holder children.
  # Selection is generic; no serial/WWN lives in the repo. `--dry-run` only prints.
  spindown = pkgs.writeShellApplication {
    name = "homelab-spindown-idle";
    runtimeInputs = with pkgs; [ util-linux coreutils findutils gnused gawk gnugrep config.boot.zfs.package sg3_utils hdparm ];
    text = ''
      dry=0; [ "''${1:-}" = "--dry-run" ] && dry=1
      # Kernel names of the disks stopped here: the log watcher ignores kernel I/O errors for exactly
      # these devices (the next probe of a stopped disk fails with "Not Ready, initializing command required").
      state=/run/homelab-spindown/stopped
      if [ "$dry" = 0 ]; then mkdir -p /run/homelab-spindown && : > "$state" && chmod 644 "$state"; fi
      # Every disk that is an ancestor of a pool member device (covers LUKS/dm-backed pools).
      members=$(
        { zpool status -P 2>/dev/null | grep -oE '/dev/[^[:space:]]+' || true; } | while read -r p; do
          lsblk -s -n -l -o NAME,TYPE "$(readlink -f "$p")" 2>/dev/null | awk '$2=="disk"{print $1}'
        done | sort -u
      )
      swaps=$(awk 'NR>1{print $1}' /proc/swaps | while read -r d; do
          lsblk -s -n -l -o NAME,TYPE "$d" 2>/dev/null | awk '$2=="disk"{print $1}'; done | sort -u)
      lsblk -d -n -o NAME,TYPE,ROTA,TRAN | awk '$2=="disk" && $3==1 {print $1, $4}' | while read -r name tran; do
        if echo "$members" | grep -qx "$name"; then echo "keep $name: zpool member"; continue; fi
        # Any ZFS label on the disk or a partition (a pool not imported YET, e.g. the old pool that
        # music-migration-mounts imports at boot, or a disk waiting to be attached) is never
        # stopped: 2026-12-12 this job stopped the old pool's disks in the middle of its import.
        # Reads the udev database only (no I/O to the disk).
        if lsblk -n -l -o FSTYPE "/dev/$name" 2>/dev/null | grep -qx zfs_member; then
          echo "keep $name: carries a ZFS label (pool not imported yet)"; continue
        fi
        # A partition with no known filesystem (udev could not read it, e.g. the disk was stopped
        # when it was probed) is unknown, and unknown is kept.
        if lsblk -n -l -o TYPE,FSTYPE,SIZE -b "/dev/$name" 2>/dev/null |
           awk '$1=="part" && NF==2 && $2 > 1073741824 {f=1} END{exit !f}'; then
          echo "keep $name: a partition with an unreadable/unknown filesystem"; continue
        fi
        if echo "$swaps" | grep -qx "$name"; then echo "keep $name: swap"; continue; fi
        # any mountpoint on the disk or its descendants (partitions, dm, md)
        if [ -n "$(lsblk -n -o MOUNTPOINTS "/dev/$name" | tr -d '[:space:]')" ]; then echo "keep $name: mounted"; continue; fi
        # an active dm/md/crypt holder on the disk
        if [ -n "$(ls -A "/sys/block/$name/holders" 2>/dev/null)" ] || ls -d /sys/block/"$name"/"$name"*/holders/* >/dev/null 2>&1; then
          echo "keep $name: has holders"; continue
        fi
        echo "idle $name ($tran): spin down"
        [ "$dry" = 1 ] && continue
        # Record first: the I/O errors can start the moment the disk stops.
        echo "$name" >> "$state"
        # SCSI: stop through the generic node (/dev/sgN). Opening the block device read-write makes
        # systemd-udevd re-probe it (blkid reads sector 0) as soon as it is closed, which then fails
        # on the stopped disk and spams "I/O error, dev sdX".
        sg=$(find "/sys/block/$name/device/scsi_generic" -mindepth 1 -maxdepth 1 -printf "%f" 2>/dev/null || true)
        case "$tran" in
          sas|scsi|fc) sg_start --stop "/dev/''${sg:-$name}" ;;
          sata|ata)    hdparm -y "/dev/$name" >/dev/null ;;
          *)           echo "skip $name: transport $tran unsupported"; sed -i "/^$name\$/d" "$state" ;;
        esac || { echo "failed to stop $name" >&2; sed -i "/^$name\$/d" "$state"; }
      done
    '';
  };
  # homelab-epp <preference>: writes amd-pstate-epp's energy_performance_preference on every
  # CPU. The gaming mode calls `sudo homelab-epp performance` on start and `balance_power` on stop.
  homelabEpp = pkgs.writeShellScriptBin "homelab-epp" ''
    set -eu
    pref="''${1:-}"
    case "$pref" in
      default|performance|balance_performance|balance_power|power) ;;
      *) echo "usage: homelab-epp <default|performance|balance_performance|balance_power|power>" >&2; exit 2 ;;
    esac
    [ "$(id -u)" = 0 ] || { echo "homelab-epp: run as root (sudo)" >&2; exit 1; }
    n=0
    for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/energy_performance_preference; do
      [ -w "$f" ] || continue
      echo "$pref" > "$f"
      n=$((n + 1))
    done
    echo "homelab-epp: $pref set on $n cpus"
  '';
in
{
  # Keep coredumps (the Notesnook/mongod crashes are worth a look) but bound them: 106 dumps
  # had grown to 819 MB. Oldest are dropped past MaxUse; never fill the disk past KeepFree.
  systemd.coredump.settings.Coredump = {
    MaxUse = "300M";
    KeepFree = "2G";
    ProcessSizeMax = "256M";
    ExternalSizeMax = "256M";
  };

  # amd-pstate-epp: balance_power at boot (audit: est. 1-4 W at light load). Not re-run on
  # switch (restartIfChanged=false) so a gaming mode's `homelab-epp performance` survives deploys.
  systemd.services.homelab-epp = {
    description = "CPU energy_performance_preference = balance_power";
    wantedBy = [ "multi-user.target" ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${homelabEpp}/bin/homelab-epp balance_power";
    };
  };

  # Unused radios (server is wired: networkd matches en* only, no bluetooth/wpa_supplicant/iwd
  # service). Takes effect at the next reboot; `modprobe mt7921e btusb` to bring them back.
  boot.blacklistedKernelModules = [ "mt7921e" "btusb" ];

  # Idle spinning disks without any ZFS label: stop them once at boot. A stopped SAS disk does NOT
  # spin up on its own (it answers "not ready, initializing command required" until it gets a
  # START UNIT); homelab-disks-ready in zfs.nix starts every stopped disk before the pools import.
  # Selection logic: see `spindown` above; check with `sudo homelab-spindown-idle --dry-run`.
  environment.systemPackages = [ homelabEpp spindown ];
  systemd.services.homelab-spindown-idle = {
    description = "Spin down idle disks that are not in any pool";
    # After every pool import, including the migration's old pool.
    after = [ "zfs-import.target" "zfs-mount.service" "zfs-l2arc-tank.service" "local-fs.target"
              "music-migration-mounts.service" ];
    wantedBy = [ "multi-user.target" ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${spindown}/bin/homelab-spindown-idle";
    };
  };
}
