# Storage layout: NVMe (rpool) vs HDD mirror (tank)

Principle: the HDD mirror is slow at small random I/O, so anything hot, small and random
(databases, thumbnails, config/state, in-progress downloads) lives on the NVMe; bulk,
sequential, large data stays on the HDD pool. The NVMe has no redundancy, so everything
valuable on it is replicated to tank every hour.

## Devices

- NVMe, 1 TB: 1 GiB ESP, 128 GiB raw partition used as L2ARC for tank, remainder
  (about 870 GB) LUKS2 containing ZFS pool `rpool` (single device).
- `tank`: two-disk mirror, natively encrypted, bulk data.

### Spinning disks must be started before the imports
A stopped SAS disk does not start by itself: it answers "not ready, initializing command required" and a pool on it
fails to import ("devices unavailable"). `homelab-disks-ready` (zfs.nix) sends START UNIT to every stopped SCSI disk
before `zfs-import-tank` and the migration import (no write, about 20 s per disk). `homelab-spindown-idle` (resources.nix)
runs after every import and never stops a disk with a ZFS label or an unreadable partition, only spare disks with
another filesystem. The smoke check `disk.ready` FAILs (complaint + ntfy) for any stopped disk that holds pool data.
2026-12-12 the spindown job stopped the old pool's disk in the middle of its boot import; this is the fix.

## What lives where

| App / data | Location | Why |
|---|---|---|
| PostgreSQL (all app DBs) | NVMe `rpool/postgres` (16K records) | Random read/write. |
| Immich thumbs, encoded-video | NVMe `rpool/apps/immich-cache` (`/srv/apps/immich-cache`), bind-mounted into `<mediaLocation>/thumbs` and `/encoded-video` | Tiny files, read constantly while browsing. |
| Immich originals, library, upload, profile, backups | HDD `/tank/apps/immich/library` | Large, written once, streamed. |
| Notesnook MongoDB | NVMe `rpool/apps/notesnook-mongo` | Database. |
| Notesnook Garage object data (attachments), Garage meta, identity keys | HDD `/tank/apps/notesnook` | Bulk objects; meta and keys are small and rarely touched. |
| Navidrome DB and cache | NVMe `rpool/apps/navidrome` | SQLite plus cover-art cache. |
| cellarr DB, hotio sidecar config, lidarr-downloader config, AppleMusic wrapper state | NVMe `rpool/apps/cellarr` | SQLite and plugin state. |
| Octo config | NVMe `rpool/apps/octo` | Small state. |
| qBittorrent profile (resume data, config) | NVMe `rpool/apps/qbittorrent` | Resume data is rewritten constantly. |
| slskd state | NVMe `rpool/apps/slskd` | Config and share cache DBs. |
| qui, Authentik files, Vaultwarden data (and Rauthy `rpool/apps/rauthy` once enabled, same sanoid/syncoid coverage) | NVMe `rpool/apps/{qui,authentik,vaultwarden}` | Small state; Vaultwarden and Authentik matter most to replicate. |
| CrowdSec data dir, Caddy data dir (ACME account, certificates) | NVMe `rpool/apps/{crowdsec,caddy}` | Small; reissuing certificates after a loss would hit rate limits. |
| In-progress torrents | NVMe `rpool/scratch/qbittorrent` (`/srv/scratch`, 1M records) | Many random piece writes before the file is complete. |
| In-progress Soulseek | NVMe `rpool/scratch/slskd-incomplete` | Same. |
| Completed downloads | HDD `/tank/media/downloads/...` | Same dataset as the library, so imports still hardlink and seeding is served from tank (L2ARC-cached). |
| Steam/Wolf state (login, Proton prefixes, shader cache) | NVMe `rpool/apps/wolf` (`/srv/apps/wolf`, 80 GB quota, 128K records) | Small files, matters to the owner; replicated like other app state. |
| Game library (Steam games, DRM-free installs, downloads) | HDD `tank/games` (`/tank/games`, 1M records, zstd, not snapshotted) | Large sequential files, re-downloadable. See `docs/gaming.md`. |
| Music library, SFTPGo files, Postgres dumps (`/tank/backups/postgres`), beets state | HDD | Bulk or already backed up. |

The qBittorrent save path and the slskd download directory are on tank, so finishing a
download is a cross-dataset move (a copy, then delete of the scratch file). The hardlink import
into the library happens afterwards inside the tank dataset.

## NVMe space budget (estimates)

| Item | Estimate |
|---|---|
| OS (`/`, `/nix`, `/var`, `/home`) | 40 GB |
| PostgreSQL (immich, vaultwarden, authentik) | 10 GB (budget 20) |
| Immich cache (thumbs about 5 GB now, encoded video grows) | 20 GB |
| Notesnook MongoDB | 5 GB (unknown until measured, budget 20) |
| Navidrome | 5 GB |
| cellarr, octo, qBittorrent, slskd, qui | 8 GB |
| Authentik, Vaultwarden, CrowdSec, Caddy | 2 GB |
| Snapshots (24 hourly + 14 daily, mostly small deltas) | 20 GB |
| Dev sandbox `rpool/dev` (`/srv/dev`, quota `homelab.devenv.quota`, `docs/devenv.md`) | up to 200 GB |
| Scratch (bound it to about 200 GB with `zfs set quota=200G rpool/scratch`) | up to 200 GB |

Total about 110 GB without scratch and dev, about 510 GB with both full, against roughly 870 GB
of usable rpool. Keep rpool under 80% used.

## L2ARC

The 128 GiB partition caches tank. ZFS cannot set cache policy per directory, only per
dataset. `tank/media` (library, downloads, seeding; children such as `tank/media/music`
inherit) has `secondarycache=metadata`: only metadata is cached, file data is not.

Why (audit 2026-12-10, about 5 h of rsync migration plus seeding and streaming): 887 GB was
written to the L2ARC but only 336 MB was read back from it (2% hit rate, 48.8k hits against
2.36M misses). Streaming and seeding are single-touch reads, so the cache just rolled over
(about 4 TB/day of NVMe writes, competing with Postgres and Immich for IO). Keeping metadata
still speeds directory walks and scans. The policy is enforced at every boot by
`zfs-dataset-properties` (modules/base/zfs.nix). The module parameters stay at their defaults
(`l2arc_write_max` is already 8 MiB/s; the measured 49 MB/s was warm-up boost on data that is
no longer admitted). Re-check `l2_hits`/`l2_misses` in `/proc/spl/kstat/zfs/arcstats` after a
few weeks; to restore data caching run `zfs set secondarycache=all tank/media` and remove the
property from the unit.

## Redundancy and restore

- sanoid snapshots `rpool/apps` (recursive) hourly x24, daily x14, and `rpool/postgres`
  (hourly x24, daily x30, monthly x6).
- syncoid replicates `rpool/apps` (recursive) and `rpool/postgres` every hour to
  `tank/replicas/rpool/{apps,postgres}`. It is a normal (non-raw) send because rpool is not
  ZFS-encrypted; the target inherits tank's encryption. Replicas are received unmounted
  (`recv -u`, `mountpoint=none` parent). The parent datasets are created by
  `zfs-replicas-parent.service`.
- `rpool/apps/immich-cache` is excluded from replication (`--exclude-datasets`): thumbnails and
  transcodes are regenerable by Immich jobs after a restore. An older replica copy, if present,
  is no longer updated and can be destroyed by the owner.
- `rpool/scratch` is not snapshotted or replicated (disposable in-progress data).
- `rpool/dev` (`/srv/dev`, dev sandbox, quota 200G) is likewise not snapshotted or replicated.
- Losing the NVMe loses at most about 1 hour of app state. Torrents in progress are
  re-downloaded. Postgres additionally has nightly dumps in `/tank/backups/postgres`.

Restore after replacing the NVMe (install per `docs/install.md`; disko recreates the empty
datasets):

1. Boot, import and unlock tank (key file restored from the offline copy).
2. Stop the apps and postgres.
3. For each dataset, find the newest snapshot: `zfs list -t snapshot -o name tank/replicas/rpool/apps/vaultwarden`.
4. `zfs send -R tank/replicas/rpool/apps@<snap> | zfs recv -F -u rpool/apps`, and the same
   for `postgres` (`-F` overwrites the empty datasets; mountpoints are legacy, so check
   `zfs get mountpoint` and `zfs set mountpoint=legacy` if the stream carried none). If a
   dataset is needed urgently, copy files from `/tank/replicas/rpool/...` after temporarily
   `zfs mount`-ing it with a mountpoint override.
5. Start postgres and the apps. If the newest backup is bad, use the nightly dump.

For an existing install (datasets added after first install), create them by hand once, e.g.
`zfs create -o mountpoint=legacy rpool/apps` and the same for each `rpool/apps/<name>` and
`rpool/scratch` (`-o recordsize=1M`), then let tmpfiles fix ownership on the next boot. Move
existing data in with `rsync -aHAX` while the app is stopped.

## Immich notes

Immich expects `thumbs/` and `encoded-video/` directly under its media location, each with a
`.immich` marker. The unit bind-mounts the NVMe directories there. When migrating, copy the old
thumbs and encoded-video (including their `.immich` markers) into
`/srv/apps/immich-cache/{thumbs,encoded-video}` before first start, or let Immich create them
on an empty media location and regenerate thumbnails from the admin jobs page.

The bind mounts exist only inside immich-server's mount namespace (`BindPaths`). From the host,
`/tank/apps/immich/library/{thumbs,encoded-video}` look empty (a `WHERE-ARE-THE-FILES.txt` pointer
only): look in `/srv/apps/immich-cache/` instead, or `nsenter -t <immich-server pid> -m`. The
smoke check `immich.encoded-video` verifies every transcode the database references exists there.
Transcode policy is `required` (`modules/apps/immich.nix`): only videos browsers cannot play
natively get a transcode, so most of the library has none by design. Audit 2026-12-11: 1014
referenced transcodes present; 783 more files (about 34 GB, copied from the old cluster in the
migration) belong to assets or a user that do not exist in this database. Untracked and
regenerable; remove only with the owner's OK.
