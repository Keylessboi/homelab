# Music library migration and cutover

State while `homelab.music.migration.active = true` (modules/apps/music/migration.nix, default for now):

- `music-migration-mounts` (oneshot, RemainAfterExit, runs at boot and on switch, idempotent):
  imports the old pool read-only as `oldtank` (altroot `/oldtank`, key `/etc/zfs/keys/oldtank.key`),
  mounts its datasets, bind-mounts `/tank/media` to `/mnt/tank-media-real` and runs
  `mount --make-private` on it (`/` is shared; without this the overlay propagates and hides the real
  directory), then bind-mounts the old music read-only over `/tank/media/library/music`.
  It never unmounts anything, on stop or on rebuild.
- `music-migration-rsync` (long-running, Nice 15, idle IO, restarts every 120 s on failure): resumable
  `rsync -aHAX --numeric-ids --chown=media` (no `--delete`) from the old music to
  `/mnt/tank-media-real/library/music`, log `/root/music-rsync.log`. On exit 0 it writes
  `/var/lib/music-migration/copy-complete` and the unit stays stopped (`ConditionPathExists=!marker`).
- Library writers are not started by boot or switch (`wantedBy = [ ]`): cellarr, cellarr-sidecar,
  octo, octo-sonic, octo-yt-dlp-shim, lidarr-downloader, and the timers beets-import,
  lidarr-slskd-stale-reaper, qbit-stalled-reaper, seed-reaper, qbit-dead-pruner,
  qbit-protected-forcestart. soulseek-cleanup and bgutil are not affected.
- slskd shares are empty (the scan of the overlaid library keeps its web UI from coming up).

Apps (navidrome, slskd) read the OLD library through the overlay. The real, partial copy is at
`/mnt/tank-media-real/library/music`. Progress: `pgrep -a rsync`, `tail /root/music-rsync.log`,
`journalctl -u music-migration-rsync`, `zfs list -o name,used tank/media`.

Layout check any time: `findmnt /tank/media/library/music` must be `oldtank/extra[...]` with `ro`;
`findmnt -T /mnt/tank-media-real/library/music` must be `tank/media`.

## Cutover (only once `/var/lib/music-migration/copy-complete` exists)

1. `systemctl stop navidrome slskd` (and confirm nothing else writes: `systemctl list-units 'podman-cellarr*'
   'podman-octo*' 'podman-lidarr*'` all inactive).
2. Final mirror, old side read-only, destination real directory:
   `rsync -aHAX --numeric-ids --chown=1000:1001 --delete-after --partial-dir=.rsync-partial --info=stats2 \
   /oldtank/extra/nfs-csi/data/media/music/ /mnt/tank-media-real/library/music/`
   then a dry run (`-n --itemize-changes`, same flags) must list nothing.
3. In the repo set `homelab.music.migration.active = false` (e.g. `homelab.music.migration.active = false;`
   in the host config), rebuild and switch. This removes the migration units, re-enables the writers'
   `wantedBy`, and restores the slskd share.
4. Remove the binds (the switch does not unmount): `umount /tank/media/library/music`, then
   `umount /mnt/tank-media-real` (or reboot; with the option false nothing recreates them, but see the
   note on the two pools below before rebooting). Confirm `findmnt -T /tank/media/library/music` is
   `tank/media` and the files are there (`ls`, `zfs list tank/media`).
5. Start and check: `systemctl start navidrome slskd`; the writers and timers start with the switch or
   `systemctl start` them; verify navidrome sees the library (scan), slskd shows its shares, cellarr,
   octo and the reapers are active and `systemctl --failed` is empty. Run `scripts/smoke-test.sh`.

Boot note: the old pool was renamed on disk to `oldtank` before the install (2026-12-09, label
verified with `zdb -l`), so `boot.zfs.extraPools = [ "tank" ]` is unambiguous. `music-migration-mounts`
imports the old pool by guid and read-only anyway.

## Later, separate step: retire the old pool and mirror its disk into `tank`

NOT part of the cutover. Needs the owner's explicit approval of the exact device (see CLAUDE.md safety
rules). Checklist, not commands to run blindly:

- [ ] Cutover finished, `copy-complete` present, a few days of normal operation, no reads from `/oldtank`
      (`lsof +D /oldtank` empty, no overlay mounted).
- [ ] A recent verified backup/replica of everything on `tank` (`zpool status -v`, a clean scrub, replicas
      current). The old pool is the only other copy of the music until this step.
- [ ] Identify the old disk by its `/dev/disk/by-id/...` path (model and serial are read on the server,
      never written into tracked files). Confirm with `zpool status oldtank` and `lsblk -o NAME,SIZE,MODEL`
      that it is the disk of `oldtank` and NOT a member of `tank` or the NVMe.
- [ ] Owner approves that exact by-id path in chat.
- [ ] Export the old pool (`zpool export oldtank`), then clear its labels only on that by-id device.
- [ ] `zpool attach tank <existing-tank-member-by-id> <old-disk-by-id>` (mirror width and sizes checked
      first: the new disk must be at least as large as the member). Watch the resilver to completion and
      run a scrub.
- [ ] Remove the key file and the migration notes that no longer apply.

## Note: Octo during the migration (2026-12-10)
Octo, octo-sonic and the yt-dlp shim run during the migration. Octo's `/music` (its download
target) points at the real new library (`/mnt/tank-media-real/library/music`); the copy has no
`--delete`, so new downloads are kept. Navidrome only sees them after the cutover. Setting
`homelab.music.migration.active = false` drops this override automatically.
