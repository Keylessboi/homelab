# Music library migration and cutover (FLAC -> Opus 192 VBR in its own dataset)

State while `homelab.music.migration.active = true` (modules/apps/music/migration.nix, default for now):

- `music-migration-mounts` (oneshot, RemainAfterExit, runs at boot and on switch, idempotent):
  imports the old pool read-only as `oldtank` (altroot `/oldtank`, key `/etc/zfs/keys/oldtank.key`),
  mounts its datasets, bind-mounts `/tank/media` to `/mnt/tank-media-real` and runs
  `mount --make-private` on it (`/` is shared; without this the overlay propagates and hides the real
  directory), then bind-mounts the old music read-only over `/tank/media/library/music`.
  It never unmounts anything, on stop or on rebuild.
- `music-dataset` (oneshot): creates `tank/media/music` (inherits tank's encryption, recordsize 1M, atime off) and
  mounts it at `/mnt/music-new` while the migration is active.
- `music-migration-transcode` (long-running, Nice 19, idle IO, 6 workers, restarts every 120 s on failure): walks the
  old music read-only and builds the new library in `/mnt/music-new`: lossless stereo (FLAC, ALAC, WAV, APE, ...)
  becomes Opus VBR 192, lossy files, multichannel lossless, covers, lyrics are copied; resumable and idempotent;
  progress in the journal and `/var/lib/music-opus/progress.json`, failures in `/var/lib/music-opus/errors.txt`,
  marker `/var/lib/music-migration/transcode-complete` when done. A deploy cannot stop or double-start it.
  Details: `docs/music-opus.md`. (It replaced the FLAC `rsync` copy; its partial result is deleted at the cutover.)
- Library writers are not started by boot or switch (`wantedBy = [ ]`): cellarr, cellarr-sidecar,
  octo, octo-sonic, octo-yt-dlp-shim, lidarr-downloader, and the timers beets-import,
  lidarr-slskd-stale-reaper, qbit-stalled-reaper, seed-reaper, qbit-dead-pruner,
  qbit-protected-forcestart. soulseek-cleanup and bgutil are not affected.
- slskd shares are empty (the scan of the overlaid library keeps its web UI from coming up).

Apps (navidrome, slskd) read the OLD library through the overlay. The new Opus library grows in
`/mnt/music-new`; the abandoned partial FLAC copy sits in `/mnt/tank-media-real/library/music` until the cutover.
Progress: `journalctl -fu music-migration-transcode`, `cat /var/lib/music-opus/progress.json`,
`zfs list -o name,used tank/media/music`.

Layout check any time: `findmnt /tank/media/library/music` must be `oldtank/extra[...]` with `ro`;
`findmnt -T /mnt/tank-media-real/library/music` must be `tank/media`.

## Cutover (only once `/var/lib/music-migration/transcode-complete` exists and the run is verified)

The library is now Opus in its own dataset `tank/media/music` (rules: `docs/music-opus.md`). Until the
cutover it is mounted at `/mnt/music-new`; Navidrome keeps reading the read-only old-pool overlay.
Order: transcode finishes and is verified -> cutover -> mirror later (no listening gate: Opus 192 VBR is approved).

Verify the run first: `journalctl -u music-migration-transcode | tail`, `cat /var/lib/music-opus/errors.txt`
(files that failed to convert were copied as-is and are listed, then retried by the timer), file counts
(`find /oldtank/extra/nfs-csi/data/media/music -type f | wc -l` against `find /mnt/music-new -type f`, the counts
match except for the intended renames), `zfs list tank/media/music`.

1. Stop the users: `systemctl stop navidrome slskd` and confirm the writers are inactive
   (`systemctl list-units 'podman-cellarr*' 'podman-octo*' 'podman-lidarr*'`), plus `systemctl stop music-opus-convert.timer`.
2. Final pass (picks up anything that changed on the old side, same rules, idempotent):
   `systemctl start music-migration-transcode` is blocked by the marker, so run it by hand:
   `music-opus mirror /oldtank/extra/nfs-csi/data/media/music /mnt/music-new --marker /dev/null`. Check `errors.txt`.
3. Free the library path. The plain directory under it holds the PARTIAL FLAC COPY of the abandoned rsync run
   (about 720 GB on `tank/media`, nothing else): delete it. Check first that nothing but that copy is there:
   `findmnt -T /mnt/tank-media-real/library/music` is `tank/media`, `zfs list -o name,used tank/media`.
   `umount /tank/media/library/music` (the old-pool overlay), `umount /mnt/tank-media-real`, then
   `rm -rf /tank/media/library/music/* ` (the owner's decision: no FLAC originals are kept on the new pool; NEVER
   touch `oldtank`), and confirm `ls -A /tank/media/library/music` is empty.
4. In the repo set `homelab.music.migration.active = false;` (host config) and push; GitOps deploys. The
   `music-dataset` unit then sets the dataset's mountpoint to `/tank/media/library/music` (it refuses and says
   "CUTOVER PENDING" in the journal while the path is mounted or not empty; fix and `systemctl restart music-dataset`).
   Check: `findmnt /tank/media/library/music` shows `tank/media/music`. The deploy also drops the migration units,
   gives Octo back its normal `/music`, restores slskd's share and re-enables the writers' `wantedBy`
   (Navidrome's `PurgeMissing` stays `never`, see step 6).
5. Start Navidrome once so it scans the Opus tree: `systemctl start navidrome`, run a full scan from its UI (or
   `Scanner` schedule), wait until it is done. New rows appear for every `.opus` file; ids stay the same for tracks
   with MusicBrainz ids (Navidrome derives them from tags), the old `.flac` rows are flagged missing.
6. Remap (Navidrome stopped): `systemctl stop navidrome`, then
   `sudo python3 scripts/navidrome-opus-remap.py /srv/apps/navidrome/data/navidrome.db` (dry run, read the counts),
   then `... --apply` (it backs the database up first). It moves plays, ratings, stars, playlists, queues,
   bookmarks and shares from the old rows to the new ones by path without extension and deletes the old rows.
   Then set `homelab.music.opus.remapPending = false;` (Navidrome may purge again) and push, `systemctl start navidrome`.
   Tested on a copy of the live database with fabricated rows: `scripts/navidrome-opus-remap-test.py`.
7. cellarr: `sudo scripts/cellarr-no-upgrades.sh --apply` (upgrades off in every quality profile; before-state saved,
   `--restore` undoes it), then trigger a rescan (`music-opus-convert` does it after each conversion run, or
   `curl -X POST -H "X-Api-Key: ..." -d '{"name":"RescanFolders"}'` on the cellarr API). Do not trigger searches.
8. Start the rest and check: `systemctl start music-opus-convert.timer slskd`, writers and timers start with the switch,
   verify Navidrome plays an Opus track and shows the old stars and playlists, slskd shares, cellarr tracks mapped,
   octo healthy, `systemctl --failed` empty, `scripts/smoke-test.sh`.

Boot note: the old pool was renamed on disk to `oldtank` before the install (2026-12-09, label
verified with `zdb -l`), so `boot.zfs.extraPools = [ "tank" ]` is unambiguous. `music-migration-mounts`
imports the old pool by guid and read-only anyway.

## Readiness check (done 2026-12-11; repeat the quick parts right before the cutover)

- Transcode finished: 2961 GB of FLAC became about 600 GB; 788 files failed to convert and were copied as-is
  (listed in `/var/lib/music-opus/errors.txt`, open dashboard issue `music.errors`). Decide before step 2 whether
  they are re-converted or accepted; the cutover does not depend on it (they play as they are).
- cellarr prefers lossless: the music root's default profile ("Dolby/Apple", same shape as "Any") allows every
  quality, and cellarr's decision engine ranks by the catalogue rank, not the list order: every lossless quality
  (FLAC, ALAC, APE, WavPack, FLAC/ALAC 24bit, WAV) ranks above every lossy one, cutoff FLAC. So a lossless
  release always wins over a lossy one when both exist; a lossy release is only taken when nothing lossless is
  found (rare). Checked on a read-only copy of `cellarr.sqlite` against cellarr's source at the deployed image
  revision (`crates/cellarr-core/src/profile.rs`, `MUSIC_QUALITY_NAMES`).
- Opus is not in cellarr's quality catalogue: a converted `.opus` file parses as "Unknown", below the FLAC
  cutoff. With upgrades on, cellarr would search FLAC again for every converted album and loop. That is why
  step 7 (`cellarr-no-upgrades.sh --apply`) is mandatory BEFORE cellarr runs against the Opus library.
  Trade-off: a lossy grab is then never upgraded to lossless later (search it by hand if needed).
- New imports get converted: `music-opus-convert.timer` (every 30 min, files older than 30 min, stereo lossless
  only, then a cellarr rescan) is active now on the staging mount (`inplace /mnt/music-new`) and follows the
  dataset to `/tank/media/library/music` when `migration.active = false` (`libRoot` in `modules/apps/music/opus.nix`).
- Writers re-enabled by step 4: cellarr, cellarr-sidecar, octo, octo-sonic, octo-yt-dlp-shim, lidarr-downloader
  and the timers beets-import, lidarr-slskd-stale-reaper, qbit-stalled-reaper, seed-reaper, qbit-dead-pruner,
  qbit-protected-forcestart get their `wantedBy` back with the switch. After step 8 check
  `systemctl list-timers | grep -E 'beets|reaper|pruner|forcestart'` and `systemctl list-units 'podman-cellarr*'`,
  and start anything the switch did not start. The smoke checks marked "off by design during music migration"
  must turn PASS.
- Not testable before the cutover: `cellarr-no-upgrades.sh` needs cellarr running (it is stopped during the
  migration); run it without `--apply` first and read what it would change.

## Later, separate step: retire the old pool and mirror its disk into `tank`

NOT part of the cutover. Needs the owner's explicit approval of the exact device (see CLAUDE.md safety
rules). Checklist, not commands to run blindly:

- [ ] Cutover finished, `transcode-complete` present, a few days of normal operation, no reads from `/oldtank`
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

## Note: Octo during the migration
Octo, octo-sonic and the yt-dlp shim run during the migration. Octo's `/music` (its download target)
points at the new Opus dataset on its staging mount (`/mnt/music-new`); the transcode never deletes, so
new downloads are kept, and `music-opus-convert` turns lossless ones into Opus. Navidrome only sees them after
the cutover. `homelab.music.migration.active = false` drops this override automatically.
