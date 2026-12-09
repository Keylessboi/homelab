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

## 2a. Install with nixos-anywhere (no physical access needed)

From a machine with Nix, target reachable over SSH as root (or user with sudo;
kexec from the running distro is used):

```
nix run github:nix-community/nixos-anywhere -- \
  --flake .#awesomemediaserver \
  --disk-encryption-keys /tmp/cryptroot.pass /tmp/cryptroot.pass \
  --target-host root@192.168.1.67
```

Place the host age key during the install: put it in an `--extra-files` directory outside git
as `var/lib/sops-nix/key.txt` (root-owned, 0400, parent 0700) and add `--extra-files <dir>`
to the command above (the same directory can carry `etc/zfs/keys/tank.key`, mode 0400).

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

At first boot enter the LUKS passphrase (console/KVM) until TPM unlock is enrolled.

## 3. Post-install: TPM2 unlock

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

- Tailscale: run `sudo tailscale up` once (no auth key in the config); check `tailscale status`.
- Reserve 192.168.1.67 for the NIC on the router.
- Rebuild: `sudo nixos-rebuild switch --flake .#awesomemediaserver`.
- Remove root SSH access from the installer path (not present in the installed system).
