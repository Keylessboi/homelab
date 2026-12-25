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

## Follow-ups from the cutover (2026-12-10)
- **CI builds, not just evaluates.** Evaluation missed an nftables syntax error and an
  upstream build break (python openexr). Build at least the firewall ruleset, the sops
  templates and the custom container wrappers in CI (`nix build .#nixosConfigurations.awesomemediaserver.config.networking.nftables...`).
- **Drop the openexr overlay** in `modules/apps/immich.nix` once nixpkgs fixes the
  build-dependency versions.
- **Navidrome purge after the cutover** (owner decides): `homelab.music.opus.remapPending` stays true, so rows of
  missing files are kept. Setting it to false purges them together with their likes; recover or re-like first.
- **Retire the old pool** (music cutover done 2026-12-25) and mirror its disk into `tank` (owner approves
  the exact by-id path): checklist in `docs/music-cutover.md`.
- **Backups off the box.** Everything is on one server: tank is a single disk until the
  mirror, and there is no offsite copy yet (owner: backup server later).
- **Clean stub dirs** left on the root dataset under `/tank` from the one boot where tank
  did not mount (about 150 KB, hidden under the mounts; remove with tank exported or via a
  bind of `/`).
- **Tailscale** needs re-authorisation by the owner (`tailscale up`).
- **Retire k3s**: remove the old NAS node from the cluster, retire Doppler, power down the
  k3s-server VM once nothing depends on it.
- **VPN-Confinement deprecation warning**: move to `vpnNamespaces.airvpn.vpn.allowedTCPPorts`
  /`allowedUDPPorts`.
- **Rotate** the SSH private keys that were exposed during the migration session.

## Dashboard users and per-user usage (owner decisions 2026-12-11, deferred)
- Users menu on the dashboard to add users and admins, through the Authentik API (owner creates an API token
  once in Authentik; stored in sops, declared only when present).
- A non-admin who logs in (OIDC via Authentik) sees only their own usage and what is left of their allocation:
  photo storage (Immich, quota claim `immich_quota`), files storage (SFTPGo quota), notes storage (Notesnook,
  if it can be measured cheaply) and game streaming time.
- Default allocation for a new non-admin user: 50 GB total across photos, files and notes.
- Needs: forward auth for the dash host open to all authenticated users with admin-only routes kept admin-only
  in the backend; a mapping from the Authentik user to each app's user; game time per user needs devices
  assigned to users (Moonlight pairings are per device).
