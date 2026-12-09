# Install procedure: awesomemediaserver

Scope: replace the current OS on the NVMe with this flake. Only the NVMe is
touched by disko. The HDDs (data pool `tank`) are never formatted by this flow.

## 0. Before wiping the NVMe (owner does this; agents never read the key)

1. Copy `/etc/zfs/keys/tank.key` from the current system to offline media
   (and verify the copy with `sha256sum` against the original).
2. The tank key is NOT stored in Doppler (boot must not depend on the internet). After
   install, restore it as root-only `/etc/zfs/keys/tank.key` (0400) from the offline copy: hex
   text, no trailing newline. The old `fast` key is not needed (pool retired).
3. Confirm the new data pool exists, is exported, and its key works:
   `zfs load-key -n <tmpname>` (see section 5 for creating it).
4. Pick a LUKS passphrase for `cryptroot` and store it in the password manager.

## 1. Prepare the repo locally

1. Secrets come from Doppler at runtime (`secrets/README.md`). Nothing to encrypt in the repo.
   Make sure the keys listed under "To add in Doppler" exist in project kubernetes, config prd.
2. Create a read-only Doppler service token for kubernetes/prd and keep it in the password
   manager. It is placed on the host after install (section 4).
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

To pre-place the Doppler token and the tank key instead of doing it after first boot, add an
`--extra-files` directory outside git (`etc/doppler/token`, `etc/zfs/keys/tank.key`, mode 0400).

## 2b. Install from the NixOS installer ISO

1. Boot the 26.11 minimal ISO, get network, copy the repo (with local disko edit)
   and `/tmp/cryptroot.pass` onto it.
2. Partition, format and mount:
   `sudo nix run github:nix-community/disko -- --mode destroy,format,mount --flake .#awesomemediaserver`
3. `sudo nixos-install --flake .#awesomemediaserver --no-root-password`
4. `reboot`

At first boot enter the LUKS passphrase (console/KVM) until TPM unlock is enrolled.

## 3. Post-install: TPM2 unlock

```
sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0+7 /dev/disk/by-partlabel/disk-nvme-luks
```
The passphrase slot is kept as fallback. Reboot to test. Caveat: a firmware/BIOS
update changes PCR 0 and TPM unlock will fail until re-enrolled
(`--wipe-slot=tpm2` then enroll again), so keep console access ready for those
events. With Secure Boot off, PCR 7 adds little; revisit with Secure Boot later.

## 4. Secrets: Doppler token and tank key

```
sudo install -d -m 0700 /etc/doppler /etc/zfs/keys
sudo sh -c 'umask 077; cat > /etc/doppler/token'       # paste the read-only service token, Ctrl-D
sudo sh -c 'umask 077; cat > /etc/zfs/keys/tank.key'   # paste the tank key from the offline copy (no trailing newline)
sudo chmod 0400 /etc/doppler/token /etc/zfs/keys/tank.key
sudo systemctl start doppler-secrets
systemctl status doppler-secrets; ls -l /run/secrets /etc/zfs/keys/
```
The first run needs internet; it also writes the encrypted offline fallback
(`/var/lib/doppler/fallback.json`). A missing Doppler key fails the unit with its name in the log.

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
