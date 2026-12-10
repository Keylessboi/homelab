# Install procedure: awesomemediaserver

Scope: replace the current OS on the NVMe with this flake. Only the NVMe is
touched by disko. The HDDs (data pool `tank`) are never formatted by this flow.

## 0. Before wiping the NVMe (owner does this; agents never read the key)

1. Copy `/etc/zfs/keys/tank.key` from the current system to offline media
   (and verify the copy with `sha256sum` against the original).
2. The tank key is NOT in the sops file (the pool must unlock without it). After install,
   restore it as root-only `/etc/zfs/keys/tank.key` (0400) from the offline copy: hex
   text, no trailing newline. The old `fast` key is not needed (pool retired).
3. Confirm the new data pool exists, is exported, and its key works:
   `zfs load-key -n <tmpname>` (see section 5 for creating it).
4. Pick a LUKS passphrase for `cryptroot` and store it in the password manager.

## 1. Prepare the repo locally

1. Secrets live in ONE sops-encrypted file, `secrets/secrets.yaml` (layout and key list:
   `secrets/README.md`), exported once from the old cluster; Doppler is retired. Before
   installing, `secrets/secrets.yaml` must exist and be committed (a flake only sees tracked
   files), and the "Keys not present in the export" list in the README must be added with
   `sops secrets/secrets.yaml`.
2. Host age key: on the OLD server, as root, generate a dedicated key that is never displayed:
   ```
   sudo sh -c 'umask 077; install -d -m 0700 /root/sops-install; age-keygen -o /root/sops-install/key.txt 2>/root/sops-install/pubkey.txt'
   ```
   The public recipient (`age1...`) is in `pubkey.txt` (the one line starting "Public key:");
   put it in `.sops.yaml` as the host recipient. Store `key.txt` on tank (root-only, 0400) so it
   survives the NVMe wipe, and copy it to offline media too. The key is NOT derived from the SSH
   host key. The owner keeps a separate recovery age key OFFLINE (its public half is the second
   recipient in `.sops.yaml`; the private half never touches the server or the repo).
3. Set the NVMe path in `hosts/awesomemediaserver/disko.nix`
   (`/dev/disk/by-id/nvme-...`, from `ls -l /dev/disk/by-id`). Do NOT commit it
   (it contains the serial): `git update-index --skip-worktree hosts/awesomemediaserver/disko.nix`.
   Flakes read the dirty working tree, so the local edit is used.
4. Write the LUKS passphrase to a local file, e.g. `printf '%s' '...' > /tmp/cryptroot.pass`.

## 2a. Headless install with nixos-anywhere (no screen/keyboard, the recommended path)

Goal: the first boot must come back on the LAN by itself. Design: the box installs the minimal
`awesomemediaserver-base` configuration first (hosts + modules/base: no apps, no secrets, no
VPN); static IP 192.168.1.67 (and .240) in both initrd and system; the LUKS volume is unlocked
by the TPM if enrolled, otherwise the initrd waits forever and answers SSH on port 2222. The
full `awesomemediaserver` configuration is switched on afterwards (section 6).

**Where to run it.** From the k3s control-plane VM (192.168.1.172) after installing Nix with the
official single-user installer (`sh <(curl -L https://nixos.org/nix/install) --no-daemon`, then
enable flakes in `~/.config/nix/nix.conf`: `experimental-features = nix-command flakes`).
Reasons: always on and wired to the same LAN (the Chromebook can sleep or drop Wi-Fi in the
middle of nixos-install), x86_64 like the target, and Nix on the weak Chromebook is avoided.
Only evaluation happens there; `--build-on remote` builds on the target's kexec installer
(23 GB RAM). Run the install inside `tmux`. Needs about 4 GB free RAM and 10 GB disk on the VM.
Copy the repo there (`rsync -a --exclude .git ~/homelab/ vm:~/hl/`, then delete `private/`
and any `*.key` in the copy: a `path:` flake is copied whole into the Nix store, and the
secrets-file path puts the whole tree into the system closure).

### Files to prepare (local, outside git, in the `~/hl-secret` directory on the VM)

```
umask 077; mkdir -p ~/hl-secret/extra/etc/secrets/initrd ~/hl-secret/extra/var/lib/sops-nix \
  ~/hl-secret/extra/etc/zfs/keys
printf '%s' '<LUKS passphrase>' > ~/hl-secret/cryptroot.pass         # NO trailing newline
ssh-keygen -t ed25519 -N '' -C initrd -f ~/hl-secret/extra/etc/secrets/initrd/ssh_host_ed25519_key
cp <host age key.txt>  ~/hl-secret/extra/var/lib/sops-nix/key.txt     # from section 1.2
cp <tank key file>     ~/hl-secret/extra/etc/zfs/keys/tank.key        # hex text, no trailing newline
chmod 0700 ~/hl-secret/extra/var/lib/sops-nix ~/hl-secret/extra/etc/zfs/keys
chmod 0400 ~/hl-secret/extra/var/lib/sops-nix/key.txt ~/hl-secret/extra/etc/zfs/keys/tank.key
```
Tree: `extra/etc/secrets/initrd/ssh_host_ed25519_key` (initrd SSH host key, mandatory: without it
the initrd secret copy fails during install), `extra/var/lib/sops-nix/key.txt`,
`extra/etc/zfs/keys/tank.key` (the key path stored in tank's `keylocation`). nixos-anywhere
extracts them as root, mode kept. The passphrase file is also the recovery key: store a copy
on tank. Passphrase and TPM: the passphrase slot always stays.

Pre-checks on the old system: `ssh travis@192.168.1.67 doas true` works (nixos-anywhere
escalates with doas and copies travis's authorized_keys to root for the installer), the
NVMe by-id name in `disko.nix` is right, and stop heavy services (k3s, docker) if you like.

### Install, in phases (so you can check before the point of no return)

```
cd ~/hl
FLAKE='path:.#awesomemediaserver-base'
nix run github:nix-community/nixos-anywhere -- --flake "$FLAKE" --build-on remote \
  --target-host travis@192.168.1.67 --phases kexec
# machine reboots into the installer on the same IP; wait for ssh (about 1-2 min)
nix run github:nix-community/nixos-anywhere -- --flake "$FLAKE" --build-on remote \
  --target-host root@192.168.1.67 \
  --disk-encryption-keys /tmp/cryptroot.pass ~/hl-secret/cryptroot.pass \
  --extra-files ~/hl-secret/extra --phases disko,install
```
(Single command alternative: drop `--phases` and the first command, add the `travis@` target.)
The wipe happens in the `disko` phase. Before rebooting, verify on the installer
(`ssh root@192.168.1.67`):
```
ls -l /mnt/boot/EFI/BOOT/BOOTX64.EFI /mnt/etc/secrets/initrd/ /mnt/var/lib/sops-nix/key.txt
ls /mnt/boot/EFI/nixos/ /mnt/boot/loader/entries/
zstd -dc /mnt/boot/EFI/nixos/*initrd* 2>/dev/null | cpio -t 2>/dev/null | grep -E 'r8169|ssh_host|authorized_keys'
```
(best effort; the initrd listing may be empty on a tool mismatch). Optional but recommended,
enroll the TPM now so the first boot unlocks by itself (PCR 7 only: Secure Boot is off so the
value is the same in the installer and in the installed system; if it does not match, the
SSH unlock below is the fallback):
```
systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 \
  --unlock-key-file=/tmp/cryptroot.pass /dev/disk/by-partlabel/disk-nvme-luks
```
Then reboot (exports the pools first):
```
nix run github:nix-community/nixos-anywhere -- --flake "$FLAKE" --target-host root@192.168.1.67 --phases reboot
```

### First boot (headless)

1. Ping 192.168.1.67 for a few minutes. If `ssh travis@192.168.1.67` answers: done, go to step 3.
2. If it does not answer on 22 but the initrd is waiting for the passphrase:
   `ssh -o UserKnownHostsFile=/dev/null -p 2222 root@192.168.1.67` then run
   `systemd-tty-ask-password-agent --query` and type the passphrase; the box continues booting
   and sshd on 22 comes up (also try the one-liner `ssh -p 2222 root@192.168.1.67 systemd-tty-ask-password-agent --query`).
   The initrd waits indefinitely (`timeout=0`, `tries=0`), so there is no deadline.
   Keys accepted: the Chromebook/godmode-dev key, the owner "servers" key, the k8s-worker key.
3. Post-boot checks (as travis, passwordless sudo): `systemctl --failed`, `zpool status rpool`,
   `sudo systemd-cryptenroll /dev/disk/by-partlabel/disk-nvme-luks` (shows the tpm2 slot if
   enrolled). Enroll the TPM now if you did not before the reboot:
   `sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 /dev/disk/by-partlabel/disk-nvme-luks`
   (asks for the passphrase), then reboot once to test (it should now come back without step 2).
4. tank: it may not be imported yet (`zpool import` lists `tank` or `tanknew`, section 5). Import with
   `sudo zpool import -f tank` (first import from another OS needs `-f`; boot does that
   automatically via `forceImportAll`, and a failed import never blocks boot or sshd), then
   `sudo zfs load-key tank && sudo zfs mount -a`. The key is already at `/etc/zfs/keys/tank.key`.
5. Switch to the full configuration (section 6): `sudo nixos-rebuild switch --flake .#awesomemediaserver`.

Failure notes: the SSH host key of the initrd differs from the running system's (port 2222 vs 22),
so `known_hosts` entries do not clash. Unreachable after a long wait means the NIC did not come up
in the initrd (check the router's lease/ARP table for 192.168.1.67 and the BIOS boot order: the
installed systemd-boot is at `\EFI\BOOT\BOOTX64.EFI` on the NVMe ESP; `efibootmgr` is not on the old
system).

## 2b. Install from the NixOS installer ISO

1. Boot the 26.11 minimal ISO, get network, copy the repo (with local disko edit)
   and `/tmp/cryptroot.pass` onto it.
2. Partition, format and mount:
   `sudo nix run github:nix-community/disko -- --mode destroy,format,mount --flake .#awesomemediaserver`
3. Before installing, copy the host age key to the new root:
   `sudo install -D -m 0400 -o root -g root key.txt /mnt/var/lib/sops-nix/key.txt`
   (`install -d -m 0700 /mnt/var/lib/sops-nix` first so the directory is 0700).
4. `sudo nixos-install --flake .#awesomemediaserver --no-root-password`
5. `reboot`

At first boot enter the LUKS passphrase (console/KVM, or over SSH on port 2222) until TPM unlock is enrolled.

## 3. Post-install: TPM2 unlock

(Headless install: already covered above, PCR 7 only.) Alternative binding PCR 0 as well:
```
sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0+7 /dev/disk/by-partlabel/disk-nvme-luks
```
The passphrase slot is kept as fallback. Reboot to test. Caveat: a firmware/BIOS
update changes PCR 0 and TPM unlock will fail until re-enrolled
(`--wipe-slot=tpm2` then enroll again), so keep console access ready for those
events. With Secure Boot off, PCR 7 adds little; revisit with Secure Boot later.

## 4. Secrets: age key and tank key

The host age key is already at `/var/lib/sops-nix/key.txt` (section 1/2). sops-nix decrypts
`secrets/secrets.yaml` with it at activation into `/run/secrets`. Check:
```
sudo ls -l /var/lib/sops-nix/key.txt /run/secrets /run/secrets/rendered
systemctl status sops-install-secrets 2>/dev/null; journalctl -b -u sops-install-secrets --no-pager | tail
```
If the key file is missing, activation fails with the path in the message. Then place the tank key:
```
sudo install -d -m 0700 /etc/zfs/keys
sudo sh -c 'umask 077; cat > /etc/zfs/keys/tank.key'   # paste the tank key from the offline copy (no trailing newline)
sudo chmod 0400 /etc/zfs/keys/tank.key
```
Rotating a secret: `sops secrets/secrets.yaml`, commit, `nixos-rebuild switch`; units that
consume it restart automatically (`restartUnits`).

## 5. The data pool `tank`

The new pool is created (on one HDD, from the old system) under a temporary name,
for example `tanknew`, with the final properties (`encryption=aes-256-gcm`,
`keyformat=hex`, `keylocation=file:///etc/zfs/keys/tank.key`, compression zstd,
ashift 12, and a `compatibility=` setting no newer than the ZFS version in this
NixOS release so the pool imports here). Copy data, export it, then after install:

```
sudo zpool import                      # lists tanknew
sudo zpool import tanknew tank         # imports and renames to tank
sudo zfs load-key -n tank              # dry run: key file matches
sudo zfs load-key tank
sudo zfs mount -a
sudo zpool export tank                 # optional; boot.zfs.extraPools imports it at boot
```
Because the import renames the pool, `boot.zfs.extraPools = [ "tank" ]` works
unchanged. Then reboot and confirm `zpool status tank`, `zfs get keystatus tank`
and mounts under `/tank`. Attach the second disk later with `zpool attach`.

Datasets expected by the app modules (create if missing, mountpoints under `/tank`):
`tank/apps/<app>` (immich, vaultwarden, notesnook, navidrome, qbittorrent, slskd,
lidarr, beets, octo, cellarr), `tank/media` (subdirs `library/{music,spatial,books}`,
`downloads/{torrents,soulseek}`), `tank/backups/postgres`.

## 6. Day-two

- Full configuration after the base install: `sudo nixos-rebuild switch --flake path:.#awesomemediaserver`
  (needs `secrets/secrets.yaml` committed/present and tank unlocked first).
- Tailscale: run `sudo tailscale up` once (no auth key in the config); check `tailscale status`.
- Reserve 192.168.1.67 for the NIC on the router.
- Rebuild: `sudo nixos-rebuild switch --flake .#awesomemediaserver`.
- Remove root SSH access from the installer path (not present in the installed system).
