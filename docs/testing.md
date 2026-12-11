# Testing

Two layers: `scripts/smoke-test.sh` (automatic, on the server) and the manual checklist below
(things only a person with a browser or phone can judge). Run both after the first full
`nixos-rebuild switch` and again for the 4-day health check (`CLAUDE.md`).

## 1. Automatic smoke test

Run on the server, as root, from the repo checkout (see `docs/install.md` for where it lives):

```
sudo scripts/smoke-test.sh                       # everything except the kill-switch test
sudo scripts/smoke-test.sh --vpn-killswitch      # also takes the VPN link down for ~1 minute
sudo scripts/smoke-test.sh --only sys,net        # sections: sys net apps vpn timers backup gaming parity
sudo scripts/smoke-test.sh --report /root/x.md   # report path (default /root/smoke-test-<date>.md)
```

Output is one line per check (`PASS`, `FAIL`, `WARN`, `SKIP`, name, detail), a summary, and a
markdown report (mode 0600) listing everything that needs attention first. Exit status is 1
if any check FAILs, 0 otherwise (WARN does not fail the run).

What the levels mean:

- FAIL: broken or unsafe, fix it (a LUKS volume without a TPM2 token counts: the next reboot
  would stall in the initrd waiting for a passphrase).
- WARN: degraded, not yet configured, or the script could not make the check concrete (these
  carry `TODO` in the detail). Read each one; some are expected early on (no scrub yet, no
  attachments, Tailscale not logged in).
- SKIP: opt-in check not run.

### Scheduled run and reporting
`modules/base/smoke-scheduled.nix`: `homelab-smoke-scheduled.timer` ticks every 30 min; the unit runs
`scripts/smoke-test.sh --scheduled --results /var/lib/homelab-smoke/results.jsonl` when 6 h passed since the
last run or a new GitOps deploy settled (5 min), and skips (retried at the next tick) while gaming mode is active or a
`WolfSteam_*` container runs. It is niced and ioniced. `--scheduled` is the light mode: no kill-switch, no third-party
AirVPN lookups, `smartctl -n standby` (a stopped disk stays stopped), report in `/var/lib/homelab-smoke/last.md`.
If a FAIL shows up the whole run is repeated after 2 min and a FAIL that passes the second time is treated as
transient. `homelab-log-watcher --smoke` then files issues (complaint source `smoke-test`, ntfy, auto-fix
queue) for every FAIL and every WARN that is not marked `off by design` / `TODO`: deduplicated per check name,
a note + push when the detail changes or the number in it grows by 25 % (at most every 5 h), WARN to FAIL files a
new louder complaint, auto-resolved when the check passes (or no longer exists). Acknowledge a known state in
`modules/base/log-watcher/smoke-ignore.txt` (reason in a comment). `timer.smoke-scheduled` checks that the
timer exists and a real run happened in the last 14 h. Check names must stay stable: they are the dedup key.

### Automatic updates (`update.*` checks, `docs/updates.md`)
`update.last-run` (the nightly job ran in the last 2 days; a failed run or a missing run is a WARN; skipped while gaming),
`update.flagged` (WARN listing images whose newer major/minor track was NOT applied: owner decides) and `update.rollback`
(an update was rolled back in the last 3 days). All three are `report-only` in `smoke-ignore.txt`. The same smoke test is
what `homelab-update-verify` runs before and after a deploy that contains an update commit; a check that goes PASS to
FAIL there triggers the automatic rollback, so check names and the PASS/FAIL semantics are load-bearing.
Test the decision logic without touching production: `homelab-update-verify post --dry-run --from A --to B
--pre-results P.jsonl --post-results Q.jsonl --pre-snapshot P.json --post-snapshot Q.json` with synthetic files.

### Migration parity (`--only parity`, `scripts/check-parity.sh`)

Config that lived outside the databases on the old cluster (see "Migration parity" in
`docs/migration-data-map.md`). `scripts/check-parity.sh` is the static half (no server needed, runs in CI):
it evaluates the configuration and asserts the declared SSO/env/scenario settings and that every key in
`secrets/secrets.yaml` has a consumer. `--only parity` is the live half: Immich `/api/server/features`
`oauth=true`, Vaultwarden `ssoEnabled`, qui OIDC enabled, and for each of them that starting the login
reaches Authentik's authentication flow (no "Redirect URI Error"); Navidrome's reverse-proxy header
login; Notesnook sign-ups disabled and Garage CORS; Authentik forward-auth providers on the outpost and
OIDC redirect URIs on the current hostnames, plus a WARN listing providers of retired apps; SFTPGo OIDC
(WARN until wired); CrowdSec custom scenario and owner whitelist.

### Safety properties

- Read-only against the system, except `--vpn-killswitch`. That test downs the WireGuard
  interface inside the `airvpn` namespace, checks that curl from the namespace fails, brings
  it up, restores the default routes and waits for recovery. If recovery fails it restarts
  `airvpn.service` (which restarts qBittorrent and slskd). A trap restores the link even if you
  press Ctrl-C. Run it when nothing important is downloading.
- Secrets come from `/run/secrets` (sops-nix) and are only handed to curl through its stdin
  config, so they never appear in `ps`, argv or the report. Every output line is scrubbed of
  any secret value the script loaded. Public IPs are masked (`a.x.x.x`). If a secret is missing
  the check becomes a WARN with a TODO instead of failing.
- Public hostnames are tested with `curl --resolve host:443:127.0.0.1`, so DNS and the router are
  not involved. Only a handful of requests per host are sent. They come from 127.0.0.1, which
  the CrowdSec whitelist does not cover (`modules/apps/security.nix`, trusted-networks). The script
  checks at the end that no loopback/LAN address got banned (`crowdsec.self-ban`); if it did:
  `cscli decisions delete --ip 127.0.0.1`.
- Tools: needs `jq`. If `jq`, `zstd`, `openssl` or `wg` are missing the script re-runs itself
  under `nix shell nixpkgs#...` (network needed). Adding them to `environment.systemPackages`
  avoids that.

### Secrets the script can use (and gaps)

| Check | Secret path | Status |
|---|---|---|
| Navidrome/Octo Subsonic ping, song count, stream | `octo/NAVIDROME_USER`, `octo/NAVIDROME_PASS` | declared in `octo.nix` |
| qBittorrent login | `qbittorrent-webui/QBITTORRENT_PASSWORD` (user `travis`) | declared in `reapers.nix` |
| slskd API | `slskd/SLSKD_WEB_USERNAME`, `SLSKD_WEB_PASSWORD` (or `SLSKD_API_KEY`) | declared in `slskd.nix` |
| cellarr API | `lidarr-api/LIDARR_API_KEY` | declared in `cellarr.nix` |
| Immich asset count and API fetches | `immich-api/IMMICH_API_KEY` | in `secrets.yaml` but NOT declared by any module, so not in `/run/secrets`. The script falls back to `sops -d` if `sops` is installed (it is not by default), otherwise to direct Postgres queries (asset count, path check, file readable). To enable the API checks: declare `sops.secrets."immich-api/IMMICH_API_KEY" = { };` in `immich.nix` (the key must be an admin key). |
| SFTPGo WebDAV PROPFIND login | `files/WEBDAV_USER`, `files/WEBDAV_PASSWORD` (or env `SMOKE_WEBDAV_USER` + `SMOKE_WEBDAV_PASS_FILE`) | does not exist. Create a restricted test user in the SFTPGo admin, add both keys with `sops secrets/secrets.yaml`, declare them in `files.nix`. Until then: WARN, and only the unauthenticated 401 check runs. Never declare a key that is not in `secrets.yaml`: `sops-install-secrets` would fail the whole activation. |

### Checks that stay WARN/TODO by design

- Health endpoint paths of octo-sonic, the yt-dlp shim, lucida-solver and Notesnook
  monograph/sync/identity/sse are not documented in this repo; the script reports "answers but
  path unverified" when it gets a 404.
- Seeding for 14 days cannot be proven by a snapshot (manual item 9).
- AirVPN ownership of the exit IP: uses `airvpn.org/api/whatismyip` and, as fallback, the ASN
  name; if both are inconclusive it is a WARN.
- Anything needing a human: see the checklist.

## 2. Manual checklist

Use the EXISTING passwords and accounts (no new ones were created; everything was migrated).
Tick each item and note failures in `docs/backlog.md` or tell the owner.

### Sign-in on every site (phone and desktop browser, once on mobile data to test the public path)

1. `https://authentik.sandstorm.chat`: log in with the existing account (+ 2FA). Open the admin
   interface and check Applications and Outposts show the embedded outpost healthy.
2. `https://vaultwarden.sandstorm.chat`: log in with email + master password, and also the "Enterprise
   single sign-on" button (SSO via Authentik).
3. `https://immich.sandstorm.chat`: log in (password or OAuth, whichever was used before).
4. `https://navidrome.sandstorm.chat`: browser first redirects to Authentik, log in, land in
   Navidrome as the same user (proxy auth).
5. `https://lidarr.sandstorm.chat` (cellarr), `https://qui.sandstorm.chat`, `https://octo.sandstorm.chat`:
   each redirects to Authentik and, after login, shows its UI (qui also offers its own OIDC login).
6. `https://files.sandstorm.chat`: log in to the SFTPGo web client; check the `/web/admin` admin login.
7. qBittorrent `http://192.168.15.1:8080` and slskd `http://192.168.15.1:5030` from the server
   itself (they live in the VPN namespace; from a LAN machine use a tunnel or `ssh -L`).

### Apps

8. Immich app (phone): connect to the server URL, scroll the timeline, open an old photo and a
   video at full resolution (original, not thumbnail), check thumbnails load fast, take a new photo
   and confirm it backs up. Check the album/people lists look unchanged.
9. Vaultwarden: open a vault item that has an attachment and download it; open a Send if any;
   in a Bitwarden client do a manual sync and a TOTP/login autofill. (Server-side: attachments
   live in `/srv/apps/vaultwarden/attachments`.)
10. Notesnook client (desktop and phone) pointed at the self-hosted URLs: sign in, sync, edit a
    note on one device and see it on the other (SSE), open a note with an attachment and an
    image. If sync fails with all `notesnook-*` health checks green, the env var set in
    `modules/apps/notesnook.nix` is the suspect (TODO in that file).
11. WebDAV: mount `https://files.sandstorm.chat/dav/` in a file manager or phone client, list,
    upload a small file, download it, delete it.
12. Music playback: in a Subsonic client (Symfonium, DSub, Feishin...) pointed at
    `https://navidrome.sandstorm.chat` (user/password, no Authentik login needed) play a FLAC track,
    seek, check gapless/transcoding, star a song. Repeat against `https://octo.sandstorm.chat`.

### End-to-end acquisition and retention

13. Request an album through Octo (search in a Subsonic client, "heart"/download an album) or in
    cellarr. Watch it flow: cellarr queue -> qBittorrent (torrent) or slskd (Soulseek) ->
    import into `/tank/media/library/music` -> Navidrome rescan -> the album plays. Confirm in
    qBittorrent/slskd that the transfer used the VPN (the smoke test's `vpn.ip` check, plus the
    torrent IP shown by a tracker or an "IP check" test torrent).
14. Soulseek removal: after the Soulseek album is imported, check `/tank/media/downloads/soulseek`.
    By hardlink: the file is gone after 6 hours (the `soulseek-cleanup` timer runs 04:30 daily, so
    it can take until the next run). By move: nothing is left behind. Empty directories vanish.
    Anything still there after 30 days is deleted as "never imported".
15. Torrent removal after seeding: for a music torrent that was imported (files hardlinked into
    the library, `stat -c %h` > 1), confirm it stays in qBittorrent until it has 14 days of seeding
    time (30 on protected trackers), and is then removed together with its files by `seed-reaper`
    (05:40 daily, `journalctl -u seed-reaper`). Confirm a torrent that was NOT imported is never removed.
16. Reboot test: reboot once and confirm the server returns by itself (TPM2 unlock), all
    containers restart, the smoke test is green again. Also try the fallback: SSH into the initrd on
    port 2222 only if the TPM unlock did not work.
17. Restore drill (when convenient, not blocking): follow `docs/storage.md` "Restore" for one
    small dataset (e.g. `tank/replicas/rpool/apps/qui`) into a scratch location and compare.

## 3. Things the tests are expected to flush out (found while reading the modules)

Unverified suspicions, not confirmed failures; the smoke-test check that would catch each is named.

- `rate_limit` in `modules/apps/security.nix` is used as a plain Caddyfile directive without a global
  `order rate_limit ...`. If Caddy refuses the config or the handler is missing, `caddy.ratelimit`
  FAILs; the fix is a `services.caddy.globalConfig` line (or wrapping it in `route {}`).
- Immich's `mediaLocation` is `/tank/apps/immich/library` while the old database stored absolute paths of the
  old deployment; `scripts/restore-after-install.sh` (step `immich-paths`) rewrites them. `immich.paths` and
  `immich.original-fs` verify the result.
- Notesnook (`notesnook.nix`): the container environment is unverified (TODO in the file), MongoDB needs
  a one-off `rs.initiate()` and Garage a one-off layout assignment: `notesnook.mongo`, `notesnook.garage*`.
- CrowdSec whitelist (`security.nix` trusted-networks) has no 127.0.0.0/8; local test traffic can be banned.

## 3. Results log

### 2026-12-10 cutover verification (after reboot test, 073cd24)

Smoke test: 172 PASS, 0 FAIL, 43 WARN. `--only vpn --vpn-killswitch`: 17 PASS (tunnel down means
no connectivity in the namespace, recovered in about 3 s, same exit IP).

| Area | Result | Notes |
|---|---|---|
| Boot / reboot | PASS | `running`, no ordering cycle in `journalctl -b`, all tank datasets mounted, migration units active (checks `boot.*`) |
| ZFS | PASS (WARN single disk) | pools ONLINE, L2ARC present, ARC max 8 GiB, no scrub yet |
| Syncoid / sanoid | PASS | all 12 `rpool/apps/*` children replicated under `tank/replicas/rpool/apps` after one manual run |
| TLS / Caddy / public DNS | PASS | 13 valid certs, DNS = WAN IP, hairpin works on the LAN. Off-LAN reachability still needs a phone on mobile data |
| Vaultwarden, Authentik | PASS | health, SSO discovery, forward auth, spoof tests |
| Immich | PASS | ping `pong`, 10775 assets, thumbnail files exist, paths under the new prefix |
| Notesnook | PASS | sync, identity, sse, monograph health 200, Garage S3 answers (403 unauthenticated) |
| VPN + slskd | PASS | exit IP differs, AirVPN confirmed, qBittorrent and slskd only in the namespace, 5030 listening, kill switch holds |
| LAN ports | PASS | only 22, 80, 443 reachable from the LAN (8080/5030 closed) |
| Security | PASS | CrowdSec + bouncer, rate limit on 13 routes, no self-ban |
| Music stack (cellarr, octo, beets, reapers) | OFF by design | reported as WARN while `homelab.music.migration.active`; re-test at the cutover (`docs/music-cutover.md`). Navidrome song count is 0 until a scan runs on the migrated library |
| Postgres dumps | WARN | first run 02:30; re-check |

Open for later: DB dumps after 02:30, music cutover re-test, off-LAN public check, `qbit.connection`
(forwarded port reachability), `beet version` traceback.
