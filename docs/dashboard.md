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
  `/var/lib/homelab-dashboard/complaints.jsonl`; resolutions are appended as `event: update` lines.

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
```
The CLI only appends under a file lock and never rewrites or creates the file. An id prefix is enough
if it is unique. See the "Complaints" section of `CLAUDE.md` for the review routine.
