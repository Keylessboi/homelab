# slskr trial (replacement candidate for slskd)

Owner decision 2026-12-12: slskd is to be replaced by slskr. This is step 1, a **parallel, disabled-by-default**
trial. Module: `modules/apps/music/slskr.nix`, check script: `scripts/slskr-compat-check.sh`.

## What it is
slskr (github.com/snapetech-org/slskr, Rust, AGPL-3.0, pre-1.0) is an slskd-compatible Soulseek daemon with its own
config (TOML/env). Claimed 10-30 MiB RSS vs ~200-260 MiB for slskd (author's idle benchmark only). Its docs pin API
compatibility to slskd ~0.26.1; we run 0.26.2. Evaluation 2026-12-11: `~/homelab-handover-report.md`, Task 4.

Installed from the pinned release archive `slskr-v<version>-x86_64-unknown-linux-musl.tar.gz` (static binary, hash
equals the release's `SHA256SUMS.txt`; no source build). Bump: change `homelab.music.slskr.version` and `.hash`
together (compare with the new release's `SHA256SUMS.txt`, convert with `nix hash convert --to sri`).

## How the trial is isolated
- Runs in the `airvpn` namespace like slskd (same `vpnConfinement`, kill switch). Never outside it.
- Web/API `5031` (slskd `5030`), bound to the namespace address, reached from the host/podman network via the same
  DNAT; the LAN is dropped by its own nft guard table (same rule as slskd). Soulseek port `6875` (slskd `6874`),
  outbound only: it is not forwarded at AirVPN. For better peer connectivity the owner forwards a port and adds it to
  `openVPNPorts`.
- Off: DHT, mesh, overlay/QUIC, pods, Spotify, Lidarr/bridge, visualizer, metrics, swagger, tracing, version check,
  persistence. No shares (`shareDirs = []`; an assertion forbids shares while `homelab.music.migration.active`).
- Auth on; API key is restricted to loopback, the podman network and the namespace (`apiKeyCidr`). No Caddy vhost,
  no LAN ports.
- Downloads: `/srv/scratch/slskr-trial/{complete,incomplete}` (rpool/scratch, not backed up, not read by the reapers or
  beets). State: `StateDirectory` `/var/lib/slskr` on rpool/var, **no new ZFS dataset**; if the trial becomes
  permanent, give it `rpool/apps/slskr` like slskd (storage.md).
- Limits: `MemoryMax=512M`, `CPUQuota=50%`. No import of slskd's DB/YAML.

## Trial steps (owner)
1. Wait until the RAM-heavy VM is gone. Use a throwaway Soulseek account, not the slskd login.
2. `sops secrets/secrets.yaml`: add `slskr/API_KEY` (16-255 chars), `slskr/SOULSEEK_USERNAME`,
   `slskr/SOULSEEK_PASSWORD`, `slskr/WEB_PASSWORD`.
3. In a small module (or `slskr.nix`) declare them (`sops.secrets."slskr/API_KEY" = { };` etc.; only after they exist
   in `secrets.yaml`, otherwise activation fails for everything) and set
   `homelab.music.slskr = { enable = true; apiKeyFile = config.sops.secrets."slskr/API_KEY".path; ... };`
   (all four `*File` options; the build asserts when one is missing).
4. `nixos-rebuild test` first, then `switch`, in the maintenance window, not while gaming.
5. `systemctl status slskr`, `journalctl -u slskr`; web UI via the host `http://192.168.15.1:5031`.
6. Compat check (needs jq): `SLSKD_URL=http://192.168.15.1:5030 SLSKD_KEY=<slskd key> SLSKR_URL=http://192.168.15.1:5031
   SLSKR_KEY=<slskr key> scripts/slskr-compat-check.sh`. Read-only; prints status codes and key-path differences and ends
   with `HOMELAB_RESULT failed=N`. Then do a manual throwaway search and download from the slskr UI and through a test
   client, since state-changing endpoints (`POST /searches`, `POST /transfers/downloads/{user}`) are not scripted.
7. Compare memory and CPU: `systemctl show -p MemoryCurrent -p CPUUsageNSec slskd slskr` after an hour of idle and after
   a few searches. Check `ip netns exec airvpn ss -tlnp` shows 5031 and 6875 and nothing listens on the host.
8. Rollback: set `enable = false`, rebuild. State in `/var/lib/slskr` and `/srv/scratch/slskr-trial` can be deleted.

## Unverified (checked only against docs and source, never run here)
Response shapes of the endpoints, batch endpoints, per-key role/CIDR via `SLSKD_API_KEYS_JSON`, the TOML key names used
(taken from the 0.2.108 config source; a wrong key makes startup fail with a config error, see the journal), that
disabling mesh/overlay fully removes QUIC/UDP listeners, behavior with an empty share list (some peers refuse to serve
users who share nothing), and the Octo/Tubifarry flows. The compat script exists to close these.

## Cutover outline (not done)
1. Only after the music cutover (`docs/music-cutover.md`, `copy-complete`, `migration.active = false`), or with shares
   still off.
2. Stop writers, add the shared library to `shareDirs`, let slskr scan it, confirm slskr is logged in with the real
   Soulseek account (stop slskd first: one login at a time).
3. Point cellarr (Tubifarry) and Octo at `http://<nsAddr>:5031` with the slskr key/web login (`compatHosts` in
   `modules/apps/lib.nix` maps the old `slskd.downloads.svc.cluster.local` name; change the target port or add an
   alias). Download dir: move to `/tank/media/downloads/soulseek` (`SLSKR_DOWNLOADS_DIR`) so retention and beets keep
   working; update `scripts/smoke-test.sh` slskd checks and `vpn.nix` ports (6874 forward, 5031).
4. Keep `/srv/apps/slskd` (and the slskd unit, disabled) for rollback until slskr has run cleanly for weeks.
