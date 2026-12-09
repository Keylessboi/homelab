# Backlog

## Self-healing platform (master plan §11) — covers every service
The goal is a homelab that runs itself: the owner is the customer, not the on-call admin.
Built after the cutover, once all apps are restored and verified.

- **Continuous reconciliation** for every service, not fixed repair schedules:
  probes per service (HTTP health, login flows, Subsonic API, sync endpoints, VPN
  tunnel and leak test, ZFS health, SMART, backup freshness, certificate expiry,
  disk space, failed systemd units, container restarts).
- **Known failures fixed deterministically** by systemd/ZFS/scripts (restart, re-mount,
  re-import, clear stuck queues, retry with backoff).
- **Unknown failures** go to an AI engineering agent dispatched by a persistent
  controller: diagnose, write a fix, test it in a disposable environment, ship it if
  it stays inside existing trust boundaries; otherwise ask the owner.
- Examples of what it must handle: failed or stuck music imports (replaces the old
  Lidarr maintenance and search-sniper jobs), broken Immich jobs, Notesnook sync errors,
  Authentik outpost failures, expired certificates, VPN drops, full disks, degraded pool.
- Persistent incident history, bounded retries, independent rollback, a protected
  recovery plane the agent cannot modify, and spending limits.
- Primary metric: human interventions per month.
