# Dashboard and complaints

`modules/apps/dashboard.nix` serves `https://dash.<domain>`: a one-page resource view (CPU, load,
RAM incl. ZFS ARC, swap, temperatures, disk usage, ZFS pool health, failed units, top services and
podman containers by CPU and memory) plus a complaint form.

## How it works
- Backend: `modules/apps/dashboard/server.py`, Python stdlib only, systemd service
  `homelab-dashboard` (DynamicUser, state in `/var/lib/homelab-dashboard`, 127.0.0.1 only, port
  option `homelab.dashboard.port`, MemoryMax 64M, CPUQuota 10%, Nice 10, ProtectSystem=strict).
- Nothing runs in the background. Stats are computed on request and cached for 3 s. CPU and per-cgroup
  CPU are deltas against the previous request (a request after more than 60 s idle sleeps 0.4 s to
  take a fresh delta). The page polls every 10 s only while the tab is visible.
- Containers are mapped by their cgroup: NixOS runs each as `podman-<name>.service`, so the unit
  name is the container name. No podman CLI calls.
- Auth: Caddy `l.protectedSite` (Authentik forward auth, no bypass paths) and the backend requires
  the `X-Authentik-Groups` header (`|`-separated) to contain `homelab.dashboard.adminGroup`
  (default `authentik Admins`), else 403. Both Caddy and the backend must pass.
- Complaints: `POST /api/complaints` (JSON, Origin or Referer must be the dash host, 10 per user per
  hour, 2000 chars, body 8 KiB, log capped at 5 MiB). One JSON line per complaint in
  `/var/lib/homelab-dashboard/complaints.jsonl`; resolutions are appended as `event: update` lines and notes as `event: note` lines (older readers ignore them).

- Disk I/O: "Top by disk I/O" is read/write bytes/s and IOPS per service or container from cgroup v2 `io.stat`
  (deltas like CPU, whole disks only, device class from `/sys/dev/block/<maj:min>`), plus per-disk totals and
  busy % from `/proc/diskstats`. ZFS writes are issued by kernel threads, so per-service write numbers understate;
  the per-disk lines show the real load.

## Trials page (`/trials`)
Admin-only page (same auth) for judging lossy image codecs on a few of the owner's photos. Evidence only:
nothing is replaced or deleted. Results live in `/var/lib/homelab-dashboard-trials/images/` (created by a
tmpfiles rule, owned by the admin user): `manifest.json` plus per photo a `view/` directory of 1:1 crops and an
overview per variant. The backend serves only `/api/trials` (the manifest) and `/trials/img/<n>/view/<file>`
behind the same authentication; there are no static public paths. The viewer offers click-to-toggle A/B, a
slider, an amplified difference view and a blind test (random order, names hidden until you answer).
The photos, bitstreams and scores are personal data and stay on the server only, not in this repo.

## Authentik side (manual, one time)
Every protected host has its own proxy provider on the embedded outpost, so `dash.<domain>` is not
covered until you add one (before that the outpost answers 404 for the host and Caddy returns an error):
1. Providers -> Create -> Proxy Provider, mode "Forward auth (single application)", external host
   `https://dash.<domain>`, a suitable authorization flow.
2. Applications -> Create "Dashboard" with that provider, slug `dashboard`.
3. Outposts -> authentik Embedded Outpost -> add the application.
4. Optional: bind a group policy so only `authentik Admins` can open the application (the backend
   enforces the group regardless).

## CLI (on the server, root)
```
sudo homelab-complaints list [--open] [--json]
sudo homelab-complaints resolve <id> "<note>"
sudo homelab-complaints wontfix <id> "<note>"
sudo homelab-complaints note <id> "<text>"        # adds a note, status unchanged
sudo homelab-complaints add --source log-watcher --app <app> --severity annoying|broken|urgent "<text>"   # prints the id
```
Complaints filed by tools carry `source` (and `submitter` = source), e.g. `log-watcher` (see `docs/log-watcher.md`).
`note` lines are shown on the dashboard under the complaint as "Note:", the resolution as "Resolution:".
The CLI only appends under a file lock and never rewrites or creates the file. An id prefix is enough
if it is unique. See the "Complaints" section of `CLAUDE.md` for the review routine.

## Storage card
- Dataset level: the backend runs `zfs list` (ZFS metadata only, cached 10 min, works as the dynamic user)
  and groups datasets per app (`rpool/apps/<app>`, postgres, system, backups). It shows on-disk size,
  logical size, what compression saves, snapshot share and per-pool totals. The old pool is listed
  separately and not ranked.
- Mixed datasets (`homelab.dashboard.scanDatasets`, default `tank/apps` and `tank/media`) hold several apps in
  one filesystem, so folder sizes need a walk. `homelab-storage-scan` (daily ~04:00, randomized, root with
  only CAP_DAC_READ_SEARCH, read-only, Nice 19, idle IO class, CPUQuota 25%, 1 h cap) does ONE pass per
  dataset collecting allocated (compressed) and apparent bytes per folder at depth 2, written to
  `/var/lib/homelab-storage-scan/storage.json`.
- Why it is gated: a walk touches every inode and wakes the HDDs. A dataset is rescanned only if its
  `used` or `logicalused` changed by 1% or more since its last scan, or the last scan is older than
  7 days; otherwise the cached numbers stay. The dashboard itself never scans.
- During the music migration `tank/media/library/music` is a read-only bind of the old pool; the scan
  uses the clean second mount of the dataset (the real copy) when one exists.
- Force a rescan: delete `/var/lib/homelab-storage-scan/storage.json` and start `homelab-storage-scan`.

## Status collector

`homelab-dashboard-status` (`modules/apps/dashboard/status_collect.py`) is a root oneshot started by a timer every
2 minutes. The dashboard service itself is sandboxed (no root, no capabilities, no ZFS or podman access), so this
helper gathers what the new overview needs and writes it atomically to
`/var/lib/homelab-dashboard-status/status.json` (world-readable). `server.py` reads that file (cached a few seconds;
missing or invalid gives `status: null`) and adds `status`, `status_age` (seconds since generation) and
`status.issues_open` (open complaints) to `GET /api`; no existing key changes.

Contents: `gaming`, `maintenance` (inside the window or not), `queues` (music library copy, Opus conversion, agent
jobs, downloads, music import inbox, storage scan, pool scrub), `checks` (replicas, dumps, snapshots, pools, certs,
blocking) and `timers` (the next 10 homelab timers with a light/moderate/heavy weight).

Why root: `zfs`/`zpool` snapshot listings, `cscli`, the Caddy certificate directory and the dump directory are not
readable by a DynamicUser. The unit runs at idle CPU/IO priority (Nice 19, 20% CPU, 128 MB) with a read-only
filesystem except its own state directory, `NoNewPrivileges` and a 90 s timeout.

What it never does: walk the media or download trees on the HDDs (only metadata: `zfs list/get`, `stat` of a few files,
a non-recursive count of the music import inbox, `systemctl show/list-timers`), change anything, or read secrets (the
qBittorrent WebUI needs a login, so downloads show the unit state only). Each probe is isolated: a failure gives that
item `ok: null` / "unknown (probe failed)" instead of aborting the run.

## Layout and themes
The page is a calm overview: one sentence on how the server is, then performance, what is using it, queues and
jobs, issues, backups and security, schedule and storage, with the older cards (Claude, gaming, GitOps, upstream
drafts, report form, complaints) below. Colour appears only where something needs attention. Theme: Auto / Light /
Dark (the whole page, menu included) and a season palette (Auto picks by month: winter Dec-Feb, spring Mar-May,
summer Jun-Aug, autumn Sep-Nov); both are remembered per browser. Owner decisions registered with
`homelab-agent-decision` (modules/base/agent-decisions.nix) show first under Queues and jobs with an
"Open decision" link (claude.ai links only).
