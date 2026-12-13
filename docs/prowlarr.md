# Prowlarr (indexer manager)

Back since 2026-12-13 (owner request). Module: `modules/apps/music/prowlarr.nix`, setup script:
`scripts/prowlarr-setup.sh`. Retention rules (14-day seeding, Soulseek removal after import) are unchanged:
Prowlarr only finds releases, cellarr and the reapers still decide what is grabbed, imported and removed.

## What runs
- nixpkgs `services.prowlarr` (static user `prowlarr`, state in `/var/lib/prowlarr` on rpool/var, a few MB; no
  new dataset), `MemoryMax=400M`, hardened unit, updates through nixpkgs only.
- Inside the `airvpn` network namespace like qBittorrent and slskd (`vpnConfinement`), so every indexer
  query exits through the VPN and nothing leaks if the tunnel drops (kill switch).
- Web UI/API on port 9696, bound to the namespace address only. `vpn.nix` style DNAT mapping
  (`portMappings`) makes it reachable from the host and the podman network; the nft table
  `vpn-ui-guard-prowlarr` drops forwarded packets from anywhere else (the LAN). No Caddy vhost, no public
  hostname, no LAN firewall port.
- Authentication: Prowlarr's own Forms login, required for all addresses (`Auth.Method=Forms`,
  `Auth.Required=Enabled`). The first visit asks the owner to create the account. Scripts use the API key
  (read from `/var/lib/prowlarr/config.xml`, never printed). Chosen over `External` because the DNAT also
  exposes the port to the podman network.
- Internal reach: qBittorrent on loopback (same namespace); FlareSolverr on the namespace bridge address
  (host side) through one firewall port opened only on the `airvpn-br` veth bridge, not on the LAN; cellarr on
  its fixed podman address `lib.nix` `cellarrAddr` (the cellarr container got `--ip` for this; the namespace
  routes to the podman subnet, not to host loopback).
- `prowlarr-seed` (only if `homelab.music.prowlarr.seedDb` is set, set on the host, null in the repo): copies the
  old SQLite database ONCE into the empty state dir; Prowlarr migrates the schema itself.

## Reaching the UI
SSH tunnel to the namespace port from your machine (host name from your SSH config):
`ssh -L 9696:192.168.15.1:9696 <server>`, then open `http://localhost:9696`.

## Setup script (`sudo scripts/prowlarr-setup.sh [--all-public-music] [--no-prune] [--dry-run]`)
Idempotent, run after a deploy, never prints keys or credentials. Local, root-only inputs live in
`/var/lib/homelab-trials/prowlarr/` (never in the repo):
- `deny.txt`: definition ids to remove (and never re-add).
- `add.txt`: Cardigann definition ids to add (enabled, default app profile). `--all-public-music` also adds
  every public definition that advertises 3000-range (audio) categories.
- `private.json`: `[{"definition": "<id>", "fields": {"<field>": "<value>"}}]`, the owner's credentials for
  private indexers; added or updated with those field values.
Steps: (a) deny list, (b) add indexers, (c) FlareSolverr indexer proxy (tag-based, only if the unit runs),
(d) qBittorrent download client from the existing sops secrets (skipped if unreadable), (e) cellarr as a
Lidarr application (saved untested while cellarr is down; it never starts cellarr and triggers no sync) and
removal of the dead Readarr application, (f) speed test and prune.

## Pruning rule
For each enabled indexer: music search (`categories=3000`, term `the`) three times. DISABLED (never deleted)
when the median exceeds `MAX_MS` (6000), when at least 2 of 3 runs error or time out, or when all runs return
no results. An indexer that fails without FlareSolverr is retried once with the `flaresolverr` tag; the tag stays
only if that helps. The table goes to stdout and to `speedtest-<date>.tsv` (0600) next to the local files. Last
line: `HOMELAB_RESULT failed=N disabled=M kept=K`. Re-enable one in the UI if a slow indexer is wanted anyway.

## Private indexers
They need the owner's credentials; counts are tracked outside the repo (put them in `private.json`).

## Checks
Smoke test `prowlarr.api`: `GET /api/v1/health` with the API key; PASS on 200 with no issues, WARN with the
number of health issues (failing indexers, unreachable proxy/application).
