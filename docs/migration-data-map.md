# Migration data map (k3s/NFS -> native NixOS)

Goal: no new passwords. Every app keeps its existing data directory or database; accounts,
API keys and sessions survive. Old paths are on the previous host, in three kinds of place
(verified against the live pods, `private/evidence/live-volumes.md`):

- `/extra/nfs-csi/...`: ZFS dataset `tank/extra` of the old data pool. Survives the NVMe wipe.
  The "`*-nas`" volumes (qBittorrent, slskd, Octo, beets config) are static local PVs that point
  at the same `/extra/nfs-csi/...` directories (ZFS, not NVMe).
- `/var/lib/rancher/k3s/storage/<pv>_<ns>_<pvc>` on node `nas`: the NAS root NVMe, WIPED by the
  install. Only these four were on it: Notesnook Mongo, cellarr-shadow-data, cellarr-sidecar-config,
  lidarr-downloader-config (plus the legacy `lidarr-config-nas`, 22 GB).
- `/var/lib/rancher/k3s/storage/...` on node `k3s-server` (a separate VM, survives): the CNPG
  PostgreSQL volume (`app-databases-1`, 25 GB; handled through dumps) and `crowdsec-db-pvc`.

Staging copies were made with `rsync -aHAX --numeric-ids` into `/tank/migration-staging/<name>`
(on the new pool, after the rename) and are placed by `scripts/restore-after-install.sh`
(next section). Containers run as uid 1000, gid 1001 = media (the cluster used gid 1000);
the script chowns media-owned data accordingly. Stop the old workloads first (scale to 0).
Not on the NAS (no kept app uses it): all 21 JuiceFS PVs are Released and the JuiceFS data
(MinIO bucket `juicefs/homelab`, 507 MB) is stale history, so nothing from it is migrated.

| App | Old location | New location | DB dump/restore? |
|---|---|---|---|
| Immich | NFS `/extra/nfs-csi/immich/immich-library` (349 GB: `library`, `upload`, `profile`, `backups`, `encoded-video`, and a stale `thumbs/` shadowed in the pod) and `immich-thumbs-local-tank` (4.5 GB, mounted only at `/data/thumbs`) | originals/library/upload/profile/backups `/tank/apps/immich/library` (copied straight from the library PVC, never staged: 111 GB were free); `thumbs` from the thumbs PVC and `encoded-video` from the LIBRARY PVC (not the thumbs PVC) go to `/srv/apps/immich-cache/{thumbs,encoded-video}` (bind-mounted into the media location). The stale `thumbs/` inside the library copy is dead weight | YES: Postgres (CNPG) dump -> native PostgreSQL (vectorchord). The DB stores absolute paths (old pod: `/data/...`), rewritten by `immich-paths` |
| Vaultwarden | NFS `/extra/nfs-csi/vaultwarden/vaultwarden-data` (only 1.2 MB: rsa_key.pem, attachments, sends, icon_cache; the real data is in Postgres) | `/srv/apps/vaultwarden` | YES: database `vaultwarden` (CNPG) -> native PostgreSQL; keep `rsa_key.pem` |
| Authentik | no volume; everything in Postgres (CNPG) | none (`/srv/apps/authentik/{media,templates,certs}` start empty) | YES: pg_dump of the authentik DB -> native PostgreSQL. Same `AUTHENTIK_SECRET_KEY` as the old cluster (images pinned to 2026.8.7, same as source) |
| Notesnook | MongoDB: local-path PVC `data-notesnook-db-0` on the NAS NVMe (542 MB); Garage: NFS `.../notesnook/notesnook-garage-tank` (1.6 GB; the older local-path `notesnook-garage` is stale, do not copy); identity keys: NFS `.../notesnook/identity-server-keys-tank/{keystore,dataprotection}` (2.9 KB, irreplaceable; pod subPaths `/app/keystore`, `/app/.aspnet/DataProtection-Keys`) | Mongo `/srv/apps/notesnook-mongo`; Garage `/tank/apps/notesnook/garage/{meta,data}`; identity `/tank/apps/notesnook/identity/{keystore,dataprotection}` (one mount per subdirectory) | Mongo: `mongorestore` of `mongo.archive.gz` into a fresh replica set (the raw data dir carries the old pod hostname in its replica-set config; kept in staging as fallback). Files: plain copy |
| Navidrome | NFS `.../navidrome/navidrome-data-nas-tank` (4.2 GB, mostly cache; the other `navidrome-data*` PVCs are stale) | `/srv/apps/navidrome/data` (cache skipped: it regenerates) | NO (SQLite file copy). Library root is `/music` in the DB; the unit bind-mounts `/tank/media/library/music` there. Remove the old `/spatial` library in the UI |
| cellarr data | local-path PVC `cellarr-shadow-data` on the NAS NVMe (23 GB; `/cellarr`, includes `.migrated-from-lidarr`) | `/srv/apps/cellarr/data` | NO (SQLite/own files) |
| cellarr sidecar | local-path PVC `cellarr-sidecar-config` on the NAS NVMe (5.0 GB although the PVC says 1Gi; hotio config + AppleMusicarr plugin under `plugins/`) | `/srv/apps/cellarr/sidecar-config` | NO |
| lidarr-downloader | local-path PVC `lidarr-downloader-config` on the NAS NVMe (336 MB) | `/srv/apps/cellarr/lidarr-downloader` | NO |
| AppleMusic wrapper state | copied from the cluster into staging as `applemusic-wrapper-state` (optional container, disabled by default) | `/srv/apps/cellarr/applemusic-wrapper-state` | NO |
| legacy lidarr config | local-path PVC `lidarr-config-nas` on the NAS NVMe (22 GB), mounted read-only by cellarr's one-shot `migrate` init container | NOT restored; stays in staging as `lidarr-config-legacy` (only needed to re-run the lidarr -> cellarr migration) | NO |
| Octo | static local PV `octo-config-nas` = `/extra/nfs-csi/downloads/octo-config-nas` (2.6 GB) | `/srv/apps/octo/config` | NO |
| qui | NFS `.../downloads/qui-config` (22 MB) | `/srv/apps/qui` | NO (users + stored qBittorrent instance + OIDC settings in its DB) |
| qBittorrent | static local PV `qbittorrent-config-nas` = `/extra/nfs-csi/downloads/qbittorrent-config-nas` (85 MB; `qBittorrent/` with BT_backup, categories.json) | `/srv/apps/qbittorrent/qBittorrent/{data/BT_backup,config/categories.json}` | NO. `qBittorrent.conf` is regenerated from the sops template (modules/apps/music/qbittorrent.nix); BT_backup is restored only if the torrent data directory is not empty (resume data for missing files is useless) |
| slskd | static local PV `slskd-config-nas` = `/extra/nfs-csi/downloads/slskd-config-nas` (1.9 GB; the volume was the whole `/app` dir) | `/srv/apps/slskd` (databases; old `slskd.yml` parked as `slskd.yml.migrated-old`, logs skipped) | NO. Re-add the API key (role readwrite, cidr = podman net + LAN) in slskd.yml for cellarr/Octo |
| seedboxapi | NFS `.../downloads/seedboxapi-config` (645 bytes, container in the qbittorrent pod) | `/tank/apps/seedboxapi` | NO |
| beets | static local PV `beets-config-nas` = `/extra/nfs-csi/music/beets-config` (1.1 GB; same directory as the unused `beets-config` PVC) | `/tank/apps/beets` (media-owned; the old `config.yaml` is kept there, not active until `useGeneratedConfig = false`) | NO |
| CrowdSec | config NFS `crowdsec-config-pvc` (2.4 MB); decisions DB local-path `crowdsec-db-pvc` on `k3s-server` (3.6 MB) | NOT restored: native CrowdSec has a new layout, bans rebuild from the logs | NO |
| SFTPGo (new) | - | `/tank/apps/files` | new, no migration (Nextcloud files stay on tank until trimmed) |
| Media | NFS `.../data/media/music`, `.../data/torrents/*` | `/tank/media/library/music`, `/tank/media/downloads/{torrents,soulseek}` | NO |

In-progress downloads are on the NVMe scratch dataset (`/srv/scratch/qbittorrent`, `/srv/scratch/slskd-incomplete`); completed files land in `/tank/media/downloads/...`.

## Paths stored inside the migrated databases

cellarr, qBittorrent resume data, Octo and slskd remember the old container paths
(`/data/media/music`, `/data/torrents/...`, `/data/torrents/soulseek`). Instead of rewriting
databases, `modules/apps/net.nix` keeps them valid: `/data -> /tank/media` on the host and, inside
the dataset, relative symlinks `/tank/media/media -> library`, `/tank/media/torrents ->
downloads/torrents`, `/tank/media/downloads/torrents/soulseek -> ../soulseek`. Containers mount
`/tank/media` as `/data` (single mount, hardlinks across library and downloads keep working).
Old in-cluster service names stored in those apps (`qbittorrent.downloads.svc.cluster.local`,
`lidarr.lidarr.svc.cluster.local`, ...) resolve through podman network aliases and `--add-host`
entries, so no URL has to be edited. Verify once in the UI that cellarr's download clients show
healthy.

## Hostnames (unchanged, all `*.sandstorm.chat`, public ACME certificates via Caddy)

immich, vaultwarden, authentik, octo (+ `/rest`), navidrome (+ `/rest`, `/share`), lidarr (cellarr),
qui, notesnook-api/auth/events/files/mono, and new `files` (SFTPGo). Forward auth (Authentik
embedded outpost on 127.0.0.1:9000) protects lidarr, navidrome, qui and octo exactly like the
`*-outpost` ingresses did; Subsonic paths bypass it with Authentik identity headers stripped.
Prowlarr keeps no public hostname (it runs inside the VPN namespace, `docs/prowlarr.md`). DNS and the router port-forward (80/443 to 192.168.1.67) must be repointed
from the old Traefik address.

## Retention (owner rule)

Torrents: removed after import AND 14 days seeding (seed-reaper timer, import = hardlinked into the
library; 30 days on protected trackers). Soulseek: hardlink-imported files removed after 6 h, empty
dirs removed, never-imported leftovers after 30 days (retention.nix). See file headers for limits.

## Restore procedure (`scripts/restore-after-install.sh`)

Run as root on the server after the full configuration is switched on; every step is a function,
`--step <name>` runs one (comma list allowed), `--all` runs the safe default order, `--list`
describes the steps, `DRY_RUN=1` prints mutations, `FORCE=1` repeats a finished copy step. Log:
`/root/restore.log`; finished steps: `/root/restore.state/`. Order and why:

1. `pool-new`: imports `newtank` as `tank` (`zpool import -f -N`), picks the key that unlocks it
   (`tank.key`, else `tank-new.key`), sets keylocation and `mountpoint=/tank`, creates
   `tank/{apps,media,backups,replicas}` if missing, clears empty stub directories left on the root
   dataset by an early tmpfiles run (ZFS refuses to mount over them), mounts, creates the library
   and app directories, and re-runs `systemd-tmpfiles`. If the OLD pool was auto-imported as `tank`
   at boot (same name, `extraPools`), it is exported first and the L2ARC partition that
   `zfs-l2arc-tank` may have added to it is removed.
2. `pool-old`: `zpool import -f -N -o readonly=on -R /oldtank <guid> oldtank`, `load-key -L` per
   locked encryption root with `oldtank.key`, then mounts that pool only (no `zfs mount -a`).
   The music source is `/oldtank/extra/nfs-csi/data/media/music`.
3. `stop-apps`, then the copy steps below, so no app writes while data is placed.
4. Music: `music-bind` makes `/mnt/tank-media-real` a NON-recursive bind of the `tank/media`
   dataset (a plain bind does not carry sub-mounts, so it always shows the real directory), then
   binds the old music read-only over `/tank/media/library/music`. `music-rsync-start` runs
   `rsync -aHAX --numeric-ids --chown=1000:1001 --partial-dir` old -> `/mnt/tank-media-real/library/music/`
   as the transient unit `restore-music-rsync` (idle I/O class, restarts on failure, resumable:
   rerun skips finished files). While the bind is active, apps that write the library or reap
   based on it (cellarr, lidarr-downloader, octo, beets, reaper and cleanup timers) are NOT started.
   Mounts are not persistent: after a reboot rerun `pool-old`, `music-bind`, `music-rsync-start`.
5. `place-*` steps (app data, ownership, layouts below), `pg-restore`, `immich-paths`,
   `notesnook-mongo`, then `start-apps`.
6. Later, when the copy has finished: `music-cutover` stops all apps and the copy, runs
   `rsync --delete-after` as a final mirror, verifies with a dry run (aborts on differences),
   unmounts both binds, and starts everything including the library writers.

Layouts the script enforces:

| Data | Result |
|---|---|
| Navidrome | `/srv/apps/navidrome/data/navidrome.db`, owner `navidrome`; cache dir empty (regenerates) |
| qBittorrent | `/srv/apps/qbittorrent/qBittorrent/config/categories.json`, `.../data/BT_backup/`, owner media; no `qBittorrent.conf` (sops template) |
| Notesnook Garage | `/tank/apps/notesnook/garage/{meta,data}` (staging must have `meta/` and `data/`), root |
| Notesnook identity | `/tank/apps/notesnook/identity/{keystore,dataprotection}`, plus a tar copy in `/tank/backups/notesnook/` |
| Immich | `thumbs` and `encoded-video` (with `.immich` markers) in `/srv/apps/immich-cache`, library chowned to `immich`, mode 0700 |
| PostgreSQL | databases `immich`, `vaultwarden`, `authentik` restored with `pg_restore --no-owner --no-acl --role=<owner>`; extensions created first by the superuser (vchord with CASCADE for `vector`) and filtered out of the restore list; roles and passwords come from the NixOS config and sops, NOT `globals.sql` |
| Notesnook Mongo | fresh `rs0` (member `notesnook-db:27017`), `mongorestore --drop --nsInclude` for the `notesnook` and `identity` databases; counts are printed (about 703 and 10 documents) |

Open points to verify after start: the Immich path rewrite (spot check prints how many sampled
originals exist), the vchord extension version against the CNPG one, Notesnook Garage keys
(bucket and key ids live in `meta/`), and the cellarr download clients showing healthy.
Boot caveat: while both pools are called `tank` on disk, `boot.zfs.extraPools = [ "tank" ]` is
ambiguous after a reboot. Either unplug the old disk, or run `CONFIRM=1 ... --step
rename-old-pool` once (a read-write import and export that only rewrites labels).

## Migration parity: where each app's configuration lives

A restored database is not a restored app. On the old cluster part of every app's behaviour was NOT
in its database: ConfigMaps and Secrets mounted as files (Immich `immich.json`, Notesnook Garage
`garage.toml`), `envFrom` ConfigMaps (Notesnook `notesnook-env`), inline pod env, init-container
scripts that rewrote config files (qBittorrent, slskd), and Authentik wiring. The cutover restored all
databases and still lost Immich's "Sign in with Authentik" and Notesnook's `DISABLE_SIGNUPS`. For a
future migration (or a rebuild from backup), restore or declare ALL of the columns below, then run
`scripts/check-parity.sh` (static, also in CI) and `scripts/smoke-test.sh --only parity` (live).

| App | In the database / state dir (restored with the data) | In files or env on the old cluster (must be declared) | Where it is declared now |
|---|---|---|---|
| Immich | users, albums, assets, API keys | `immich.json` from Secret `immich-config` via `IMMICH_CONFIG_FILE`: OAuth (Authentik), integrity checks; DB/Redis env | `services.immich.settings` (`oauth`, `integrityChecks`) in `immich.nix`; client secret from sops `immich-config/IMMICH_CONFIG_JSON` |
| Vaultwarden | vault, users, orgs | `SSO_*`, `SMTP_*`, `PUSH_*`, `SIGNUPS_ALLOWED`, `DOMAIN`, `DATABASE_URL` (pod env + Secrets `vaultwarden-oidc`, `smtp`, `vaultwarden-admin`) | `vaultwarden.nix` (`environment` + `vaultwarden.env` template). The old pod had no `ADMIN_TOKEN`; the admin panel is new and token-protected |
| Authentik | providers, applications, flows, policies, brands, outposts, users, email stage, tokens | env only: `AUTHENTIK_SECRET_KEY` (must be identical), DB, SMTP host/port/TLS, error reporting off; no blueprints, media or templates were mounted | `authentik.nix`. Provider redirect URIs live in the DB and carry the hostnames, which did not change |
| Notesnook | Mongo `notesnook` + `identity`; Garage metadata (bucket, keys, CORS rules) and data; identity signing keys | ConfigMap `notesnook-env` (`DISABLE_SIGNUPS`, `INSTANCE_NAME`, `*_PUBLIC_URL`, hosts/ports), ConfigMap `notesnook-garage` (`garage.toml`), Secret `notesnook` | `notesnook.nix` (`peers`, `appEnv`, templates). Garage region is `garage` on both Garage and the sync server now (it was `us-east-1` on both before; they only have to agree) |
| Navidrome | users, playlists, stars, library root `/music` | `ND_*` env: reverse-proxy auth header and whitelist, Last.fm, scan schedule, session timeout, sharing, purge mode; outbound HTTP proxy (gluetun) | `navidrome.nix` (`settings` + `navidrome.env`). The outbound VPN proxy is NOT reproduced (egress is direct) |
| qui | users, instances, OIDC login state | `QUI__OIDC_*` env + Secret `qui-oidc`; `config.toml` (session secret) lives in the data dir | `qui.nix`; `config.toml` restored with `/srv/apps/qui` |
| qBittorrent | resume data, categories (`categories.json`) | `qBittorrent.conf` was rewritten at every pod start by an init container (queue limits, interface, AutoRun hook, proxy off); WebUI password | `qbittorrent.nix` (sops template). tun0 binding and the AutoRun hook are replaced by the VPN namespace |
| slskd | transfer DB, share cache | `slskd.yml` was rendered at every pod start (API key, share cache, connection timeouts); Soulseek and API credentials | `slskd.nix` (`settings`, `slskd.env`) |
| cellarr (+ sidecar, lidarr-downloader) | everything (SQLite, sidecar `/config`, plugin) | `CELLARR_*` env, sidecar API key, `LIDARR_API_KEY` shared with Octo, reapers, lidarr-downloader | `cellarr.nix`; keys from sops |
| Octo (+ octo-sonic, yt-dlp shim, bgutil) | `/app/config` (settings.json, history, playlists) | `Subsonic__*`, `Soulseek__*`, `Lidarr__*`, `LastFm__*`, `Notifications__*` env | `octo.nix` |
| beets | `library.blb` | `config.yaml` + `chroma.yaml` from ConfigMap `beets-config-file` (the old setup catalogued the library in place: no copy/move/write) | `beets.nix` runs a different job (inbox import with move/write); the old file is kept at `/tank/apps/beets/config.yaml`, not active. Owner decision pending |
| CrowdSec | decisions DB (not migrated) | ConfigMaps: custom scenarios (loose `http-generic-bf`, 401/403 POST brute force), owner-IP whitelist parser, acquisition, `config.yaml.local`; bouncer key | `security.nix`; owner WAN addresses must be set privately (`homelab.security.whitelistIps`) |
| Caddy (was Traefik) | ACME account and certificates | middlewares: crowdsec bouncer, rate-limit 100/s burst 200, Authentik forward-auth, strip-auth-headers on the Subsonic bypass paths | `lib.nix`, `security.nix`, per-app vhosts |
| SFTPGo | users, folders | none (new). The old Nextcloud logged in through Authentik | `files.nix`; OIDC not wired yet (needs an Authentik provider and `files/FILES_OIDC_CLIENT_SECRET`) |
| FlareSolverr | none | `LOG_LEVEL=info`, `TZ` | `flaresolverr.nix` |

Authentik providers that outlived their apps (Nextcloud, Memos, Pelican, PeerTube, Bookdl OAuth
providers; proxy providers for retired hosts) are still attached to the embedded outpost: removal
candidates, listed by `smoke-test.sh --only parity` (`authentik.stale`), never removed automatically.

Rules for the next migration:

1. For every pod, diff its env, `envFrom`, mounted ConfigMaps/Secrets and init-container scripts
   against the new module (`kubectl get deploy -o json`, list keys of Secrets by name only). Anything
   not in a PVC is config that must be declared.
2. Secrets exported to `secrets/secrets.yaml` must have a consumer: `scripts/check-parity.sh` fails
   on an unconsumed key, which is how an unwired export shows up.
3. Add an assertion for every new SSO or behaviour-defining setting to `scripts/check-parity.sh` and a
   live check to `sec_parity` in `scripts/smoke-test.sh`.
