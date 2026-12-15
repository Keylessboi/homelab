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
- Web/API `5041` (slskd `5030`), bound to the namespace address, reached from the host/podman network via the same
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

## Trial phases (self-provisioned, owner request 2026-12-13)
The trial is ON in `modules/apps/default.nix` (`homelab.music.slskr = { enable = true; soulseekLogin = false; }`, comment
"turn off after the evaluation"). The owner creates nothing by hand for phase A.

**Phase A, API shape only, no Soulseek contact (current).** `soulseekLogin = false`: `auto_connect` and `reconnect` are
off (config and `SLSKR_AUTO_CONNECT/RECONNECT` env) and slskr is given NO Soulseek credentials at all (no placeholder
account: with neither `slsk-username` nor `slsk-password` credential present its systemd credential store reports "none
configured", checked in `credential_store.rs` at v0.2.108). It never talks to the Soulseek server, so searches and
downloads cannot complete; this phase only tests the HTTP API (`scripts/slskr-compat-check.sh`, login, options, memory).
- `generateTrialSecrets` (default true): unit `slskr-trial-secrets` (root, oneshot, before `slskr`, idempotent) creates
  `/var/lib/homelab-trials/slskr/` (0700 root) with `api_key` (32 bytes hex) and `web_password` (24 chars) only when
  missing (umask 077, nothing is echoed to the journal, nothing in the Nix store). `apiKeyFile` and `webPasswordFile`
  default to those files.
- Read the web password (user `slskr`) as root: `sudo cat /var/lib/homelab-trials/slskr/web_password`. The API key is
  `sudo cat /var/lib/homelab-trials/slskr/api_key`. Delete the directory to rotate (the next start recreates them).

**Phase B, real Soulseek connection (not enabled).** Needs a Soulseek account the OWNER registers by hand once, never a
generated username: the Soulseek server rules forbid automated or randomly generated account creation
(https://www.slsknet.org/news/node/681; see the login section of the protocol notes in the Nicotine+ docs), and the
trial shares the AirVPN exit IP with slskd, so a ban would hit the real login too. Then add the credentials to sops
(`slskr/SOULSEEK_USERNAME`, `slskr/SOULSEEK_PASSWORD`, declare them), and set `soulseekLogin = true` with
`soulseekUsernameFile`/`soulseekPasswordFile`. The build asserts if they are missing.

## Trial steps
1. Wait until the RAM-heavy VM is gone, and until the owner is not gaming.
2. `nixos-rebuild test` first, then `switch`, in the maintenance window.
3. `systemctl status slskr-trial-secrets slskr`, `journalctl -u slskr`; web UI via the host `http://192.168.15.1:5041`.
4. Compat check (needs jq): `SLSKD_URL=http://192.168.15.1:5030 SLSKD_KEY=<slskd key> SLSKR_URL=http://192.168.15.1:5041
   SLSKR_KEY=<slskr key> scripts/slskr-compat-check.sh`. Read-only; prints status codes and key-path differences and ends
   with `HOMELAB_RESULT failed=N`. State-changing endpoints (`POST /searches`, downloads) need phase B.
5. Compare memory and CPU: `systemctl show -p MemoryCurrent -p CPUUsageNSec slskd slskr` after an hour of idle and after
   a few searches (phase A has no searches). Check `ip netns exec airvpn ss -tlnp` shows 5041 and 6875 and nothing listens on the host.
6. Rollback: set `enable = false`, rebuild. State in `/var/lib/slskr` and `/srv/scratch/slskr-trial` can be deleted.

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
3. Point cellarr (Tubifarry) and Octo at `http://<nsAddr>:5041` with the slskr key/web login (`compatHosts` in
   `modules/apps/lib.nix` maps the old `slskd.downloads.svc.cluster.local` name; change the target port or add an
   alias). Download dir: move to `/tank/media/downloads/soulseek` (`SLSKR_DOWNLOADS_DIR`) so retention and beets keep
   working; update `scripts/smoke-test.sh` slskd checks and `vpn.nix` ports (6874 forward, 5041).
4. Keep `/srv/apps/slskd` (and the slskd unit, disabled) for rollback until slskr has run cleanly for weeks.

## Cutover test 2026-12-15 (slskr on port 6874, slskd stopped)
Owner decision: in the maintenance window slskr takes the one forwarded Soulseek port and slskd is not started, to test
search and a small download properly. `homelab.music.slskd.enable = false` (option in `slskd.nix`; the unit is not
defined, `/srv/apps/slskd` and the `slskd/*` sops secrets are untouched) and `homelab.music.slskr.listenPort = 6874`
(both set in `modules/apps/default.nix`). No new port is opened: 6874 was already in `openVPNPorts`, the web/API port
stays 5041 (DNAT + LAN guard as before).
- While slskd is off: Octo's Soulseek search/download fails (it still points at 5030), the cellarr Soulseek client fails
  its test, `lidarr-slskd-stale-reaper` finds no client. The smoke test reports the slskd checks as WARN
  `off by design` (`slskd_off` in `scripts/smoke-test.sh`), so nothing is filed.
- Exact steps, pass/fail test and rollback: "Cutover and rollback" below.
