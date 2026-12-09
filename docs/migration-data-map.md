# Migration data map (k3s/NFS -> native NixOS)

Goal: no new passwords. Every app keeps its existing data directory or database; accounts,
API keys and sessions survive. Old paths are on the previous host (`/extra/nfs-csi/...` are
the NFS-CSI volumes, `local-path` volumes are under `/var/lib/rancher/k3s/storage/<pv>_<ns>_<pvc>`);
new paths are on `tank` (bulk) or on the NVMe `rpool` (hot state under `/srv/apps`, see `docs/storage.md`). Rsync with `-aHAX --numeric-ids`, then `chown -R media:media` the
dirs marked media (the containers run as uid 1000, gid 1001 = media; the cluster used
gid 1000). Stop the old workloads first (scale to 0).

| App | Old location | New location | DB dump/restore? |
|---|---|---|---|
| Immich | NFS `/extra/nfs-csi/immich/immich-library` (+ `immich-thumbs-local-tank`) | originals/library/upload/profile/backups `/tank/apps/immich/library`; thumbs + encoded-video (`immich-thumbs-local-tank`) `/srv/apps/immich-cache/{thumbs,encoded-video}` (bind-mounted into the media location) | YES: Postgres (CNPG) dump -> native PostgreSQL (vectorchord) |
| Vaultwarden | NFS `/extra/nfs-csi/vaultwarden/vaultwarden-data` (attachments, rsa_key.pem, sends, icon_cache) | `/srv/apps/vaultwarden` | YES: database `vaultwarden` (CNPG) -> native PostgreSQL; keep `rsa_key.pem` |
| Authentik | no volume; everything in Postgres (CNPG) | none (`/srv/apps/authentik/{media,templates,certs}` start empty) | YES: pg_dump of the authentik DB -> native PostgreSQL. Same `AUTHENTIK_SECRET_KEY` as the old cluster (images pinned to 2026.8.7, same as source) |
| Notesnook | MongoDB local-path PVC `data-notesnook-db-0`; Garage NFS `.../notesnook/notesnook-garage-tank`; identity keys NFS `.../notesnook/identity-server-keys-tank` | Mongo `/srv/apps/notesnook-mongo`; Garage and identity keys `/tank/apps/notesnook/{garage,identity}` | NO for files (copy the Mongo data dir with the writer stopped); optional mongodump as safety |
| Navidrome | NFS `.../navidrome/navidrome-data-nas-tank` (navidrome.db, cache) | `/srv/apps/navidrome/data` | NO (SQLite file copy). Library root is `/music` in the DB; the unit bind-mounts `/tank/media/library/music` there. Remove the old `/spatial` library in the UI |
| cellarr data | local-path PVC `cellarr-shadow-data` (`/cellarr`, includes `.migrated-from-lidarr`) | `/srv/apps/cellarr/data` | NO (SQLite/own files) |
| cellarr sidecar | local-path PVC `cellarr-sidecar-config` (hotio config + AppleMusicarr plugin under `plugins/`) | `/srv/apps/cellarr/sidecar-config` | NO |
| lidarr-downloader | local-path PVC `lidarr-downloader-config` | `/srv/apps/cellarr/lidarr-downloader` | NO |
| Octo | NFS `/extra/nfs-csi/downloads/octo-config-nas` | `/srv/apps/octo/config` | NO |
| qui | NFS `.../downloads/qui-config` | `/srv/apps/qui` | NO (users + stored qBittorrent instance + OIDC settings in its DB) |
| qBittorrent | NFS `.../downloads/qbittorrent-config-nas` (`qBittorrent/` with BT_backup, categories.json) | `/srv/apps/qbittorrent/qBittorrent/{data/BT_backup,config/categories.json}` | NO. `qBittorrent.conf` is regenerated from the Doppler template (modules/apps/music/qbittorrent.nix); copying BT_backup is optional because most torrents were trimmed |
| slskd | NFS `.../downloads/slskd-config-nas` | `/srv/apps/slskd` | NO. Re-add the API key (role readwrite, cidr = podman net + LAN) in slskd.yml for cellarr/Octo |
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
Prowlarr is retired. DNS and the router port-forward (80/443 to 192.168.1.67) must be repointed
from the old Traefik address.

## Retention (owner rule)

Torrents: removed after import AND 14 days seeding (seed-reaper timer, import = hardlinked into the
library; 30 days on protected trackers). Soulseek: hardlink-imported files removed after 6 h, empty
dirs removed, never-imported leftovers after 30 days (retention.nix). See file headers for limits.
