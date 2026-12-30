# Problem log (doctor)

Purpose: one place that records every problem found on this server, its cause, its fix and what now prevents or
detects it, so the same fault is not diagnosed twice. Every fix to `modules/`, `scripts/`, `hosts/`, `flake.nix`
or `.github/` adds or updates an entry here in the same commit, and the commit carries the trailer
`Doctor: D-YYYYMMDD-N` (or `Doctor: none` for a non-fix change). Enforced by `.githooks/commit-msg` and by the
`doctor-trailer` CI job. No secrets, serials, public IPs or content names in entries (public repo).

Entry format, newest first:

```
## D-YYYYMMDD-N <short title>
- Status: open | fixed | mitigated | wontfix
- First seen: YYYY-MM-DD
- Symptom: what was observed
- Root cause: why
- Fix: what was changed (commit short hash)
- Prevention: check, alert or guard that now catches it
- Related: complaint ids, docs
```

N counts per day starting at 1 (date of first sighting). When a commit fixes an existing entry, edit that entry
(Status, Fix, Prevention) and use its id in the trailer.

## D-20261229-13 A refusal on the last step (NVIDIA) ended the session instead of returning to opencode free
- Status: fixed
- First seen: 2026-12-30
- Symptom: the GTA session stayed on NVIDIA NIM after an earlier rollover and died at 06:33 UTC on a WARP timeout, although opencode free was available.
- Root cause: on NVIDIA every refusal was "already-last", which only retried NVIDIA and dropped the fallback state, so the return-to-opencode path could never fire.
- Fix: a refusal on NVIDIA bounces back to the original model once the last fallback is at least 60 s old (`plugin-lib/kilo-fallback-core.ts`).
- Prevention: unit tests cover the bounce after 60 s and the no-bounce case right after a fallback.
- Related: D-20261229-11, D-20261229-12, `modules/apps/larpcode-plugins/`

## D-20261230-2 The fork release binary embedded a store path and the deploy build refused it
- Status: fixed
- First seen: 2026-12-30
- Symptom: homelab-gitops failed on every run with "fixed output derivation 'larpcode-linux-x64' is not allowed to refer to other store paths" after the larpcode release downloaded; the server stayed on 1.1.1.
- Root cause: the fork release binary was compiled on this host with the Nix toolchain, so its ELF interpreter pointed at /nix/store/...-glibc. Nix 2.35 (landed with the nightly update) rejects fixed-output artifacts containing store references, so the pinned package could not build.
- Fix: the release binary is republished as 1.1.2-egress.2 with the standard /lib64/ld-linux-x86-64.so.2 interpreter (nix-ld serves it on this host, exactly like the upstream binary); the module pins the new version and hash.
- Prevention: fork release builds must produce store-free binaries; the pinned build now fails closed instead of half-deploying.
- Related: D-20261230-1, `modules/apps/larpcode.nix`

## D-20261230-1 LarpCode server switched to the fork build (egress stability)
- Status: fixed
- First seen: 2026-12-30
- Symptom: a second larpcode server stopped the shared WARP tunnel and dropped in-flight requests (ECONNRESET, "WARP is not ready"), and the watchdog tore down freshly rotated tunnels.
- Root cause: upstream 1.1.1 stops a tunnel owned by another live server, and counts probe misses on a tunnel that is still coming up.
- Fix: the server runs the fork release 1.1.2-egress.1 (Keylessboi/LarpCode, commit 39e1e00): the owner check keeps a tunnel owned by a live server, and a fresh tunnel has a 60 s grace window. Upstream issues: Tazmyan/LarpCode#67 and #69.
- Prevention: the release hash is pinned in the module; the rollover fallback covers any remaining drops.
- Related: D-20261229-12, D-20261229-13, `modules/apps/larpcode.nix`

## D-20261229-12 A dropped tunnel socket ended the session instead of rolling over
- Status: fixed
- First seen: 2026-12-30
- Symptom: "Provider error after 6 retries: ECONNRESET: The socket connection was closed unexpectedly" ended the session with no model switch.
- Root cause: another LarpCode server (a T3 provider start) took over the shared WARP tunnel and closed the in-flight socket. The fallback only handled WARP-not-ready, not a reset of the same tunnel.
- Fix: an ECONNRESET or "socket connection was closed" provider.transport error counts as a rollover trigger (`plugin-lib/kilo-fallback-core.ts`).
- Prevention: the rollover test covers the socket reset. The shared-tunnel takeover itself is upstream (see the LarpCode issue to file).
- Related: D-20261229-10, D-20261229-11, `modules/apps/larpcode-plugins/`

## D-20261229-11 GTA session stayed on NVIDIA after the free pool recovered
- Status: fixed
- First seen: 2026-12-30
- Symptom: after a rollover to NVIDIA NIM the session kept running there, although opencode free is usually available and faster.
- Root cause: the fallback only moved forward through the chain and never returned to the session's original model.
- Fix: after 5 minutes on a fallback, the next generation step switches the session back to its original model if it is still on a fallback model; a refusal there takes the normal chain again (`plugin-lib/kilo-fallback-core.ts`, `plugins/larpcode-kilo-fallback.ts`).
- Prevention: the return path has unit tests (cooldown, return, manual model change are covered).
- Related: D-20261229-9, D-20261229-10, `modules/apps/larpcode-plugins/`

## D-20261229-10 WARP outage ended the GTA session instead of rolling over
- Status: fixed
- First seen: 2026-12-30
- Symptom: "WARP is not ready: watchdog: WARP health check failed: trace probe timed out" ended the session after 10 retries with no model switch.
- Root cause: a tunnel freshly rotated at 04:17 UTC failed three 5 s trace probes and the watchdog tore it down. The fallback only handled pool refusals, so a WARP outage (provider.transport) was retried into the same outage.
- Fix: a "WARP is not ready" provider.transport error counts as a rollover trigger and uses the same chain (Kilo Free, then NVIDIA NIM) (`plugin-lib/kilo-fallback-core.ts`).
- Prevention: the rollover test covers the WARP message; the probe timing that tears down a just-rotated tunnel is still open (see the watchdog, `larpcode-egress-service.ts`).
- Related: D-20261229-7, D-20261229-9, `modules/apps/larpcode-plugins/`

## D-20261229-9 Kilo Free busy answer (provider.rate-limit) did not roll over to NVIDIA; GTA session stopped
- Status: fixed
- First seen: 2026-12-30
- Symptom: a session on `larpcode/free` answered "Sign up for free to continue and explore 500 other models ... come back later", the session failed at 00:04 UTC, and the NVIDIA step never ran.
- Root cause: Kilo Free reports a busy pool as `provider.rate-limit`, which the fallback treated as a local limit and ignored.
- Fix: `provider.rate-limit` counts as a pool refusal when the model is Kilo Free (`plugin-lib/kilo-fallback-core.ts`); other rate limits are still ignored.
- Prevention: the Kilo Free check is tied to the provider, not the error text; the unit test covers the Kilo busy message reaching the NVIDIA step.
- Related: D-20261229-7, D-20261229-8, `modules/apps/larpcode-plugins/`

## D-20261229-8 Kilo fallback plugin failed to load (yield inside a plain callback)
- Status: fixed
- First seen: 2026-12-29
- Symptom: the fallback plugin logged "failed to load plugin" (AggregateError: "yield" is reserved in strict mode), so no refusal was ever handled.
- Root cause: a `yield*` sat inside a plain async callback in the hook.
- Fix: the hook body keeps every `yield*` inside `Effect.gen` and returns errors as data; `Effect.catchAllCause` (absent in this Effect version) is no longer used.
- Prevention: the plugin is built with bun before it is copied in; the live log is the check.
- Related: modules/apps/larpcode-plugins/plugins/larpcode-kilo-fallback.ts

## D-20261229-7 WARP not-ready windows lasted minutes; fallback chain had no last resort
- Status: fixed
- First seen: 2026-12-29
- Symptom: sessions failed with "WARP is not ready: watchdog" while the tunnel restarted, and when both the opencode shared pool and Kilo Free refused there was nothing left to use.
- Root cause: the WARP guard only recovered a tunnel already in `phase=failed`, so the `starting` window was never recovered, and its 20 s base backoff stretched outages. The fallback stopped at Kilo Free.
- Fix: the guard also recovers a stalled `starting` phase with a 5 s base backoff and a 5 s tick (`modules/apps/larpcode-plugins/plugin-lib/warp-guard-core.ts`, `plugins/larpcode-warp-guard.ts`); the fallback chains opencode free pool to Kilo Free to NVIDIA NIM `moonshotai/kimi-k3.1-pro` (`plugin-lib/kilo-fallback-core.ts`), with tests.
- Prevention: the guard tick runs every 5 s and covers both `starting` and `failed`; the chain state tracks how far a session has fallen so refusals roll over in order without looping.
- Related: D-20261229-4, D-20261229-6, `modules/apps/larpcode-plugins/`

## D-20261229-6 Kilo Free fallback never fired on a free-pool refusal; rotation stalled with autoReset off
- Status: fixed
- First seen: 2026-12-29
- Symptom: a session on an opencode free model failed with the shared-pool refusal and did not move to Kilo Free; no IP rotation followed.
- Root cause: the pool refusal reaches the session as `provider.free-limit` (status 429, body `FreeUsageLimitError`), not `provider.shared-pool-limit`, so the fallback plugin ignored it. Separately, the local `autoReset: false` setting left rotation waiting on a rotation round (`roundActive`), so a normal refusal never rotated.
- Fix: the fallback plugin accepts both refusal types (`modules/apps/larpcode-plugins/plugin-lib/kilo-fallback-core.ts`), with a test. `autoReset` is restored to its default on the owner's machine (local setting, not in this repo).
- Prevention: the fallback matches the wire type LarpCode actually emits; the session database holds the stored type to check against.
- Related: `modules/apps/larpcode-plugins/`

## D-20261229-5 GitOps refused to deploy a merged pull request (doctor-trailer CI failure)
- Status: fixed
- First seen: 2026-12-29
- Symptom: `homelab-gitops.service` failed with `CI failed for <merge sha>; not deploying it` and
  `doctor-trailer: failure` right after PR #3 was merged with GitHub's merge button.
- Root cause: the `doctor-trailer` job in `.github/workflows/check.yml` checks every commit in the push range,
  including the merge commit. GitHub's API lists the merged files on a merge commit, so it "touches modules/",
  but the generated merge message has no `Doctor:` trailer. The PR's own commit had a valid trailer.
- Fix: the job skips commits with more than one parent; the merged commits are in the same compare range and are
  still checked one by one. The docs-only follow-up commit on master had already unblocked the deploy.
  Also moved the entries D-20261229-2..4 (and the ones next to them) out of the format code block.
- Prevention: merging a PR with the merge button no longer blocks GitOps; squash merges (one parent) are still checked.
- Related: complaint 20261229-084848-66ad, `.github/workflows/check.yml`, `modules/base/gitops.nix`

## D-20261229-4 LarpCode WARP stalled for minutes; free-pool refusals had no fallback
- Status: fixed (plugins in the repo; `larpcode-setup` installs them on deploy)
- First seen: 2026-12-29
- Symptom: opencode requests failed with `WARP is not ready: watchdog: WARP health check failed: trace probe timed out`, and free-pool refusals ended the session with no fallback.
- Root cause: the egress watchdog tore the tunnel down after 3 probe timeouts and nothing retried setup, so one stall lasted about 7 minutes (diag log: rotation 12:47, probe timeouts 12:59-13:00, recovery 13:07). Free-pool refusals had no route to Kilo Free.
- Fix: dev's OpenCode plugins, installed by `larpcode-setup` from `modules/apps/larpcode-plugins/`. `larpcode-warp-guard` re-runs WARP setup with backoff and never changes mode (no switch to Direct or Tor). `larpcode-kilo-fallback` switches the session to `larpcode/free` on `provider.shared-pool-limit`, never on Kilo Free refusals, one fallback per refusal.
- Prevention: the guard retries on its own. The fallback is covered by unit tests only so far; confirm it in a live run after deploy.
- Related: `modules/apps/larpcode.nix`, `modules/apps/larpcode-plugins/`

## D-20261229-3 SSH port-probe ignore rule did not match (wrong unit name)
- Status: fixed
- First seen: 2026-12-29
- Symptom: log-watcher issue `sshd-session: error: kex_exchange_identification: read: Connection reset by peer [preauth]`
  right after D-20261229-2 was deployed.
- Root cause: the D-20261229-2 regex was anchored to `sshd.service:`, but since OpenSSH 10 the line is logged by the
  `sshd-session` binary and the watcher names it `sshd-session:` (like the `mm_reap` rule). Same local probe of the
  host's own addresses, no outside source.
- Fix: the regex in `modules/base/log-watcher/ignore.txt` accepts both `sshd.service` and `sshd-session`; tested
  against both variants and against other sshd errors (still reported).
- Prevention: test ignore regexes against the exact `name: text` the watcher builds (`homelab-log-watcher --dry-run`).
- Related: complaint 20261229-081106-c66d, D-20261229-2

## D-20261229-2 Log watcher files an issue for SSH port probes that reset the connection
- Status: fixed
- First seen: 2026-12-29
- Symptom: log-watcher issue `sshd.service: error: kex_exchange_identification: read: Connection reset by peer [preauth]`.
- Root cause: a local port probe opens TCP 22 on each of the host's own addresses (LAN, Tailscale, airvpn bridge) and
  closes it before the SSH banner: about 300 such connections a day, about 10 of which end with a TCP reset, which
  sshd logs at level error. No login attempt and no outside source. Harmless.
- Fix: narrow regex for the two pre-banner kex_exchange_identification variants in `modules/base/log-watcher/ignore.txt`.
- Prevention: other sshd errors (auth failures, crashes, other preauth errors) are still reported; CrowdSec is unaffected.
- Related: complaint 20261229-075752-6cc6

## D-20261228-10 T3 Code rejected LarpCode as "OpenCode 1.1.1 is known to be broken"
- Status: fixed
- Symptom: T3 Code's OpenCode provider refused the version and asked for 2.0.18 or newer.
- Root cause: T3 reads `opencode --version`; LarpCode prints its own release number, not the OpenCode 2.3.0 base.
- Fix: `opencode` on the dev PATH is a wrapper that reports the base version and runs LarpCode otherwise.
- Prevention: the base version is noted in `modules/apps/larpcode.nix`; check it on a major LarpCode update.

## D-20261228-9 LarpCode: hand-installed setup would be undone; sessions compacted every turn
- Status: fixed
- Symptom: LarpCode had been installed by hand over OpenCode; `godmode-setup` still wanted npm OpenCode. Its server
  listened on a random port. Sessions, even brand-new ones, ran automatic compaction after every turn.
- Root cause: the module did not know about LarpCode. The loop: REA's MCP tools were sent with every request (about
  115k tokens), so a first request was already 150-170k with a 160k compaction trigger, which no summary can shrink.
- Fix: `modules/apps/larpcode.nix` pins the release and sets hostname and port; `rea.nix` registers REA with
  `codemode: true` (first request: 151k before, 37k after).
- Prevention: if compaction repeats, check the first request's size in `opencode.db`; new MCP servers should use code mode.

## D-20261229-1 nightly update failed: prowlarr 3.2.1 from nixpkgs did not build
- Status: fixed
- First seen: 2026-12-29
- Symptom: `homelab-updates.service` failed at "building awesomemediaserver" (`etc` -> 1 dependency failed).
- Root cause: the nixos-26.11 bump took prowlarr 3.1.0 -> 3.2.1; its `global.json` asks for .NET SDK 10.0.405,
  nixpkgs has 10.0.404, so `dotnet restore` in `dotnetConfigureHook` stopped with "A compatible .NET SDK was not found".
- Fix: `modules/apps/music/prowlarr.nix` sets `services.prowlarr.package` to prowlarr with `global.json` removed,
  only from 3.2 on (the current 3.1.0 derivation is unchanged). Built 3.2.1 with the override locally.
- Prevention: the updater fails closed (no push) and the log watcher files it; drop the override once nixpkgs
  builds prowlarr unmodified.
- Related: complaint 20261229-010331-ca65

## D-20261228-1 nightly updates skipped the pinned agent tools
- Status: fixed
- Symptom: OpenCode stayed at its pinned release until the owner updated it from T3 Code; the next setup run would have put the old one back.
- Root cause: `update-images.py` only follows container images and `flake.lock`; OpenCode, T3 Code and `agy` are version pins in modules.
- Fix: `PINS` in `scripts/update-images.py`; OpenCode pin moved to the release the owner installed; `t3code` restarts on deploy.
- Prevention: every new version pin in a module gets a `PINS` entry.

## D-20261225-3 cellarr RssSync/MissingItemSearch time out on slow sidecar release searches
- Status: open
- First seen: 2026-12-25 (13 timeouts 12-25..12-28; latest MissingItemSearch 2026-12-29 10:30 UTC)
- Symptom: podman-cellarr.service logs "RssSync ... job execution timed out; reaping and retrying ...
  timeout_secs=1800" (also MissingItemSearch). Before each one, the plugin indexers (AppleMusicarr, Slskd, Lucida,
  Tubifarry) log "lidarr sidecar: error sending request for url (http://127.0.0.1:8687/api/v1/release?albumId=N)"
  exactly 2 minutes apart.
- Root cause: every sidecar-backed plugin indexer asks the sidecar (podman-cellarr-sidecar, Lidarr plugin host in
  cellarr's network namespace) for `/api/v1/release` of the same album. The sidecar runs a full interactive search
  (artist refresh + all its own indexers, e.g. "Processing 68 releases") per call, which takes longer than cellarr's
  client timeout of about 120 s. So each album costs about 4 x 120 s and a 30-minute job covers only about 4 albums
  of a backlog of about 63k missing items. The sidecar itself is healthy (`/ping` answers in ms from the namespace).
  It is worst right after a restart (the sidecar re-refreshes artists).
- Fix: none yet. cellarr exposes no setting for the sidecar request timeout, the job timeout or a per-album
  sidecar result cache (only `plugins.dotnet_sidecar_url`). Options for the owner: route fewer indexers through
  the sidecar (cellarr indexer settings), or an upstream cellarr change to share one sidecar search across the
  plugin indexers / raise the timeout.
- Update 2026-12-29: the job still times out (MissingItemSearch failed permanently 2026-12-29 10:30 UTC after
  its retries). The sidecar now mostly answers instead of the client timing out: in 24 h, 662 "lidarr sidecar: the
  sidecar has no album ... (its metadata profile may exclude this album type ...)" vs 49 "error sending request".
  Each answer still takes about 2 min (the sidecar refreshes the whole artist first), so one album still costs
  about 4 x 2 min and every one of those calls ends with no result. Possible levers, for the owner: widen the
  sidecar's metadata profile (album types) so the refresh finds the albums cellarr asks for, or route fewer plugin
  indexers through the sidecar. Not changed by the agent (it changes what the sidecar tracks).
- Prevention: the log watcher reports each timeout.
- Related: complaints 20261225-041223-a39f, 20261225-044425-a6af, 20261228-014654-d6d5, 20261228-021621-8aea, 20261228-142010-3d78, 20261228-173058-f014, 20261229-053241-72f9; D-20261226-3.

## D-20261227-3 Dev sandbox node workers (MainThread) OOM-killed at the dev.slice limit, filed by the log watcher
- Status: fixed
- First seen: 2026-12-27
- Symptom: log-watcher issue on unit `kernel`: "Memory cgroup out of memory: Killed process N (MainThread) ...
  UID:1100", three times within a minute (about 5.4 GB anon RSS each).
- Root cause: agent work in `godmode-opencode.service` (dev.slice) started node processes (thread name
  `MainThread`, e.g. REA's MCP node runtime) that grew to the slice MemoryMax (7 GiB); the memcg OOM killer
  (oom_memcg=/dev.slice) killed them. The OpenCode server stayed up (NRestarts=0); no homelab service was affected.
  Third per-binary rule in a day (java, opencode, now MainThread).
- Fix: the per-binary java and opencode rules in `modules/base/log-watcher/ignore.txt` are replaced by one rule for
  memcg OOM kills of any process owned by uid 1100 (user dev, used only by the sandbox).
- Prevention: other uids still reach the watcher; a restart loop of `godmode-opencode.service` is still reported,
  and steady growth is covered by `homelab-leakwatch`.
- Related: complaint 20261227-234119-1b90, D-20261227-1, D-20261227-2, docs/devenv.md

## D-20261227-2 Dev sandbox OpenCode server OOM-killed at the dev.slice limit, filed by the log watcher
- Status: fixed
- First seen: 2026-12-27
- Symptom: log-watcher issue on unit `kernel`: "Memory cgroup out of memory: Killed process N (opencode) ... UID:1100",
  once.
- Root cause: agent work in `dev.slice` (several claude/python processes plus the OpenCode server at about 2 GB RSS)
  reached the slice MemoryMax (7 GiB); a python task triggered the memcg OOM killer (oom_memcg=/dev.slice) and the
  kernel killed the biggest task, the `opencode` server of `godmode-opencode.service`. Restart=always started it
  again 11 s later (NRestarts=1). The sandbox limit worked as designed; no homelab service was affected.
- Fix: ignore regex in `modules/base/log-watcher/ignore.txt` for memcg OOM kills of `opencode` owned by uid 1100
  only, next to the java and qemu rules.
- Prevention: other binaries and uids still reach the watcher; a restart loop of `godmode-opencode.service` is still
  reported, and steady growth of the server is covered by `homelab-leakwatch`.
- Related: complaint 20261227-090307-37de, D-20261227-1, docs/devenv.md, docs/godmode.md

## D-20261227-1 Dev sandbox java (jadx) OOM-killed at the dev.slice limit, filed by the log watcher
- Status: fixed
- First seen: 2026-12-27
- Symptom: log-watcher issue on unit `kernel`: "Memory cgroup out of memory: Killed process N (java) ... UID:1100",
  three times in two minutes.
- Root cause: a jadx decompile (REA) started from `godmode-opencode.service` in `dev.slice` grew to 2-4 GB RSS per
  JVM; the slice reached its MemoryMax (7 GiB) and the kernel killed the biggest task (oom_memcg=/dev.slice). The
  sandbox limit worked as designed; no homelab service was affected.
- Fix: ignore regex in `modules/base/log-watcher/ignore.txt` for memcg OOM kills of `java` owned by uid 1100 only,
  next to the existing qemu rule.
- Prevention: OOM kills of other binaries or uids still reach the watcher; for big decompiles give jadx a smaller
  heap (`-Xmx` via `JAVA_OPTS`) or fewer threads (`-j`) so it fits under the dev.slice limit.
- Related: complaint 20261227-001247-992d, docs/devenv.md, docs/rea.md

## D-20261226-6 gatttool segfault core dump filed by the log watcher
- Status: fixed
- First seen: 2026-12-26
- Symptom: log-watcher issue on a `systemd-coredump@...` unit: "Process N (gatttool) of user 0 terminated
  abnormally without generating a coredump" (a twin crash as uid 1100 dumped core seconds earlier).
- Root cause: BlueZ's deprecated `gatttool --primary`, run by hand from the dev sandbox (user dev, once via sudo),
  segfaults with a NULL dereference in `enc_read_by_grp_req` (connect_cb -> gatt_discover_primary) when the LE
  connection is not usable. Upstream tool bug during a developer experiment; no homelab unit runs gatttool.
- Fix: ignore regex in `modules/base/log-watcher/ignore.txt` for gatttool core dumps of uid 0/1100 only.
- Prevention: crashes of other binaries or uids still reach the watcher; prefer `bluetoothctl` over gatttool.
- Related: complaint 20261227-000259-2619

## D-20261226-5 Navidrome "UPDATE user SET last_access_at" times out during a library scan
- Status: fixed
- First seen: 2026-12-25
- Symptom: navidrome.service logged level=error "SQL: UPDATE user SET last_access_at ..." with "context deadline
  exceeded" (elapsed 1-9 s), followed by the warning "Could not update user's lastAccessAt"; the log watcher filed it.
- Root cause: Navidrome 0.65 runs scans in a separate scanner subprocess that writes to the same SQLite database.
  While it holds the write lock (here a short scan right after new files arrived, plus a selective rescan), the
  main process's best-effort last-access update hits its short context timeout. Every sighting (5 in 7 days)
  ended within a second of a scan finishing. Requests are still served; only the last-access timestamp is skipped.
- Fix: ignore regex for that exact statement with "context deadline exceeded" in
  modules/base/log-watcher/ignore.txt. No runtime change; Navidrome stayed active and healthy.
- Prevention: other SQL errors and timeouts still reach the watcher; a stuck database shows as failed API
  requests in the smoke test.
- Related: complaint 20261226-170656-cf8b, D-20261226-4

## D-20261226-4 Navidrome logs "Requested MediaFileID not found" for a stale client song id
- Status: fixed
- First seen: 2026-12-26
- Symptom: navidrome.service logged level=error "Requested MediaFileID not found" once, paired with a
  Subsonic getSong "Song not found" (error 70); the log watcher filed it as an issue.
- Root cause: a client requested a song id that has no row in media_file at all (not even flagged missing).
  Navidrome ids are derived from the file path; the library moved to the Opus dataset and was rescanned
  (2026-12-25), so ids cached by players before that no longer exist. Navidrome answers correctly with error 70.
- Fix: ignore regex for that line in modules/base/log-watcher/ignore.txt. No runtime change; Navidrome was healthy.
- Prevention: a real library problem still shows in the Navidrome scan errors and the smoke test.
- Related: complaint 20261226-165355-f0ba, docs/music-cutover.md

## D-20261226-3 cellarr MissingItemSearch times out on dead migrated Prowlarr indexers
- Status: mitigated
- First seen: 2026-12-26
- Symptom: podman-cellarr.service logged "MissingItemSearch ... job execution timed out ... timeout_secs=1800";
  the job failed permanently after 5 attempts. Every album search logged "indexer search failed" for each
  Prowlarr indexer.
- Root cause: cellarr's database, migrated from the old cluster, still held 16 enabled Torznab indexers that point
  at the old in-cluster Prowlarr service name (not in `lib.nix` `compatHosts`, so it does not resolve) with old
  Prowlarr indexer ids. The re-seeded Prowlarr answers those ids with 404/410, so even a host alias would not have
  fixed them. Each indexer cost about 5 s per album before it failed, so one search pass could not finish within
  the 30-minute job timeout. In addition, Prowlarr has no cellarr application yet, so it has never pushed its
  current indexers to cellarr. `prowlarr-setup.sh` step (e) fails with HTTP 000 because the airvpn namespace
  cannot reach the cellarr address (it has a route to the podman subnet, but packets are dropped).
- Fix: runtime only, no repo code change. The 16 stale indexers are disabled in cellarr (not deleted; a root-only
  backup of the indexer list is in the local prowlarr trials directory). Search now runs only on the indexers
  that work.
- Open: the forwarding from the namespace to cellarr is VPN/firewall territory and is left to the owner. Once it
  works, run `sudo scripts/prowlarr-setup.sh --no-prune` so Prowlarr registers cellarr (fullSync) and pushes its
  enabled indexers. After that, the disabled stale entries can be deleted in the cellarr UI.
- Prevention: the smoke test `prowlarr.api` health and the log watcher report failing indexers.
- Related: complaint 20261226-030734-e246, `docs/prowlarr.md`.

## D-20261226-2 lucida-solver prints a BrokenPipeError traceback after a slow challenge
- Status: fixed
- First seen: 2026-12-25
- Symptom: podman-lucida-solver.service logged "Traceback ... HTTPError 500 ... BrokenPipeError" (once on
  12-25, once on 12-26); the log watcher filed it. The same search succeeded on the client's retry.
- Root cause: FlareSolverr timed out solving the upstream challenge (90 s) and answered 500; by then the Lidarr
  plugin had already closed its connection, so writing the 502 reply raised BrokenPipeError, which the stdlib
  HTTP server prints as a full traceback. Upstream slowness, not a solver fault.
- Fix: modules/apps/music/scripts/lucida-solver.py logs the upstream failure as one line and treats a client
  disconnect while replying as normal (one line, connection closed) instead of an unhandled exception.
- Prevention: real exceptions elsewhere in the handler still produce tracebacks and are filed by the log watcher.
- Related: complaint 20261226-023853-9da1.

## D-20261226-1 Dashboard status snapshot times out while the HDDs are busy
- Status: fixed
- First seen: 2026-12-26
- Symptom: homelab-dashboard-status.service "Failed with result 'timeout'" after 90 s, almost every run from
  01:50 while music-opus-convert was reading the library (normal run about 14 s).
- Root cause: the replica check ran one `zfs list -t snapshot` per replica dataset (18 datasets plus one listing,
  each with its own 15-30 s subprocess timeout), all reading tank metadata from the HDDs; under contention the
  sum passed TimeoutStartSec=90s. The process sat in D state in `zfs list`.
- Fix: one recursive `zfs list -t snapshot -r tank/replicas` (modules/apps/dashboard/status_collect.py) and
  TimeoutStartSec 5min (modules/apps/dashboard.nix); the timer is OnUnitActiveSec, so a slow run never overlaps.
- Prevention: failing units are filed by the log watcher; per-call timeouts still mark a check "unknown".
- Related: complaint 20261226-020656-6153.

## D-20261225-2 music-import-ledger fails: no subcommand given
- Status: fixed
- First seen: 2026-12-25
- Symptom: music-import-ledger.service exits 2, "the following arguments are required: m".
- Root cause: the unit runs the script without arguments, the script required one; hidden while off during the migration.
- Fix: no argument means sync (modules/apps/music/scripts/music-import-ledger.py).
- Prevention: failing units are filed by the log watcher and the smoke test.

## D-20261225-1 beets-import fails after the music cutover
- Status: fixed
- First seen: 2026-12-25
- Symptom: beets-import.service fails with PermissionError creating /var/empty/.config; the first cutover switch failed on it.
- Root cause: the unit runs as a user with no home and set no BEETSDIR; hidden while the job was off during the migration.
- Fix: BEETSDIR=/tank/apps/beets/state (modules/apps/music/beets.nix), also in the smoke test's beet calls.
- Prevention: a failing unit is filed by the log watcher and the smoke test.

## D-20261223-5 Songs Octo downloads during the music migration never appear in Navidrome
- Status: fixed
- First seen: 2026-12-23
- Symptom: songs downloaded or hearted through Octo since 2026-12-10 do not show in the library and do not become likes.
- Root cause: Octo saves to the new dataset (/mnt/music-new) while Navidrome still read the read-only old-pool
  overlay. The conversion finished 2026-12-11 but the cutover (docs/music-cutover.md) stayed a manual step: AGENTS.md
  still told agents to wait for the `copy-complete` marker of the abandoned rsync run, and no check reported it.
- Fix: cutover run 2026-12-25 (owner approved); migration mode off; stale marker wording removed.
- Prevention: smoke check `music.cutover` WARNs while the conversion is finished and migration mode is still on. Run `nix flake check --no-build` before pushing: the option
  does not exist in the `-base` profile, so it cannot be set in the host file.
- Related: complaint 20261223-113134-e8bb

## D-20261223-4 Log watcher files Navidrome scrobble_buffer UNIQUE constraint on a repeated scrobble
- Status: fixed
- First seen: 2026-12-23
- Symptom: log-watcher complaint for navidrome.service: `SQL: INSERT INTO scrobble_buffer ...` and "Error sending
  Scrobble" with `UNIQUE constraint failed: scrobble_buffer.user_id, service, media_file_id, play_time` (2 lines in 2 h).
- Root cause: ListenBrainz was unreachable (its API host served a certificate for another name, then timed out), so
  scrobbles stay queued in scrobble_buffer for retry. A client re-submitting the same scrobble (same play time) then
  collides with the queued row. The queued copy is kept and retried, nothing is lost; navidrome is healthy.
- Fix: ignore regexes for exactly that unique-key collision in `modules/base/log-watcher/ignore.txt`. The ListenBrainz
  outage itself is upstream and only logs warnings ("Will be retried").
- Prevention: other navidrome SQL errors are still reported; a lasting scrobble outage is visible as warnings.
- Related: complaint 20261223-075150-7d75

## D-20261223-3 Log watcher files Notesnook identity OIDC request rejections from a scanner
- Status: fixed
- First seen: 2026-12-23
- Symptom: four log-watcher complaints for podman-notesnook-identity.service (UserInfoEndpoint "No access token
  found", DeviceAuthorizationEndpoint, AuthorizeRequestValidator "client_id is missing", AuthorizeEndpoint).
- Root cause: an external scanner read /.well-known/openid-configuration on the public auth host and hit every
  listed endpoint without parameters. IdentityServer4 logs the rejected requests at level fail. The service stayed
  healthy and CrowdSec banned the source (http-probing) at once.
- Fix: regex with reason in modules/base/log-watcher/ignore.txt for the endpoint and request-validator rejections
  (next to the existing TokenValidator entry).
- Prevention: a really broken identity service shows as a failed unit or a failing smoke check (notesnook health probe).
- Related: complaints 20261223-013639-553e, 20261223-013651-d759, 20261223-013703-f8e2, 20261223-013715-afcc

## D-20261223-2 fcc-tailnet.service fails at boot with "unexpected state: NoState"
- Status: fixed
- First seen: 2026-12-23
- Symptom: after the nightly reboot fcc-tailnet.service failed (`tailscale serve` printed "unexpected state:
  NoState"), so the Claude proxy API was not offered on the tailnet (log-watcher complaint 20261223-011700-c1a9).
- Root cause: the unit was only ordered after tailscaled.service; tailscaled counts as started before its backend
  has loaded state and connected, and `tailscale serve` refuses to run in that state. A oneshot does not retry.
- Fix: ExecStartPre in modules/apps/free-claude-code.nix waits up to 90 s for BackendState Running, then fails loudly.
- Prevention: the unit now fails (and the log watcher files it) only if tailscaled is genuinely not up after 90 s.
- Related: complaint 20261223-011700-c1a9, docs/free-claude-code.md

## D-20261223-1 CrowdSec could not read the Claude proxy API access log
- Status: fixed
- First seen: 2026-12-23
- Symptom: crowdsec.service logged "Error setting up tail for /var/log/caddy/access-http:__:8083.log ... permission
  denied" (log-watcher complaint 20261223-000604-667e).
- Root cause: the loopback API site `http://:8083` (modules/apps/free-claude-code.nix) had no `logFormat`, so the
  NixOS default (`access-<site address>.log`) was used with Caddy's default mode 0600; CrowdSec reads `access-*.log`
  as user crowdsec (group caddy) and needs 0640.
- Fix: explicit `access-claude-proxy-api.log` with `mode 0640` and `format json`; the old file chmodded to 0640 at
  runtime so the existing glob match stops failing (no data touched).
- Prevention: same rule as D-20261215-1: every Caddy site outside `security.nix`'s host list sets its own
  `logFormat` with `mode 0640` and a file name without the site scheme.
- Related: D-20261215-1, docs/free-claude-code.md

## D-20261222-2 Claude proxy: provider sign-in redirects to localhost, Copilot sign-in unavailable
- Status: fixed
- First seen: 2026-12-22
- Symptom: in the admin UI, ChatGPT "Connect" ended on a localhost page on the owner's device; GitHub Copilot did not connect.
- Root cause: the UI only offers the default (browser, localhost callback) sign-in; the service had no Copilot CLI.
- Fix: device code is the default sign-in (package patch); the pinned Copilot CLI version is on the service path.
- Prevention: the patch fails the build if upstream changes that line; the CLI version is documented next to the pin.
- Related: docs/free-claude-code.md

## D-20261222-1 Smoke test FAILs auth.claude-proxy although the admin UI is behind forward auth
- Status: fixed
- First seen: 2026-12-22
- Symptom: smoke FAIL `auth.claude-proxy`: unauthenticated GET / returned 302 (location: /admin).
- Root cause: false positive. The claude-proxy site redirects `/` to `/admin` by design before any auth;
  `/admin` (and everything under it) does forward auth and redirects to Authentik (checked live, forged
  identity headers too). The generic AUTH_HOSTS check only probed `/` and wanted a redirect to Authentik.
- Fix: scripts/smoke-test.sh probes `/admin` for claude-proxy in the forward-auth and spoof checks.
- Prevention: `auth.claude-proxy` and `fcc.admin-auth` both test the protected path now.
- Related: complaint 20261222-152538-6295, docs/free-claude-code.md

## D-20261220-3 Log watcher files Immich ffmpeg stderr ("built with gcc") after a VAAPI encode hiccup
- Status: fixed
- First seen: 2026-12-20
- Symptom: log-watcher issues on immich-server.service: `ERROR [Microservices:MediaRepository] built with gcc ...`,
  then (same event) `ERROR [Microservices:MediaService] Error occurred during transcoding: ffmpeg exited with code 251`.
- Root cause: one VAAPI (h264_vaapi) encode failed on its first frame ("invalid VASurfaceID", ffmpeg exit 251).
  Immich logs ffmpeg's full stderr at ERROR via MediaRepository, then retried the video in software and encoded it
  successfully about 80 s later. One failure in 7 days; the next VAAPI transcodes succeeded. Nothing was broken.
- Fix: modules/base/log-watcher/ignore.txt ignores the MediaRepository stderr dump, the "Retrying with ...
  acceleration disabled" line (90e9566) and the MediaService "Error occurred during transcoding" line. The first
  fix kept that line on the wrong belief that it is the only trace of a failed software retry.
- Prevention: with accel = "vaapi" (modules/apps/immich.nix), Immich 3.4.x does not catch a failing software retry,
  so the job fails with `Unable to run job handler (AssetEncodeVideo): ...` at ERROR, which stays reported.
- Related: complaints 20261220-184429-835c, 20261220-184441-4c8a

## D-20261220-2 Smoke test FAILs a timer whose run was killed by the nightly reboot
- Status: fixed
- First seen: 2026-12-20
- Symptom: smoke FAIL `timer.music-opus-convert`: "last run result: failed" right after the nightly update's kernel
  reboot (01:12). The unit itself was fine; its 30-min runs before succeeded with failed=0.
- Root cause: the reboot stopped an in-flight run (SIGTERM, "Failed with result 'signal'"). After the reboot
  `timer_check` in `scripts/smoke-test.sh` reads the last run from the journal (D-20261216-1) and took that
  shutdown kill for a real failure.
- Fix: a last journaled run that failed with result 'signal' in a previous boot, within the last 5 min of that boot,
  counts as interrupted by the reboot (PASS with that note); the timer runs it again in the new boot.
- Prevention: crashes, non-zero exits, OOM kills and signal kills earlier in a boot or in the current boot still FAIL.
- Related: complaint 20261220-013019-2f00, D-20261216-1

## D-20261220-1 Log watcher files Vaultwarden "Static file not found: *.css.map"
- Status: fixed
- First seen: 2026-12-20
- Symptom: issue for `podman-vaultwarden.service`: `[oidcwarden::api::web][ERROR] Static file not found: <n>.css.map`
  (two lines within a second, after two 404s on web_files). Service active, vault working.
- Root cause: a browser with devtools open asks for the source maps of the web vault CSS; the bundled web vault
  does not ship `.map` files and oidcwarden logs every missing static file at ERROR. Not a server fault.
- Fix: regex in `modules/base/log-watcher/ignore.txt` for `Static file not found: *.map` on this unit only.
- Prevention: other missing static files and a failed or restarting unit are still reported.
- Related: complaint 20261220-001547-6b87, docs/log-watcher.md

## D-20261219-2 Log watcher reports dev sandbox (God Mode) log lines despite the dev.slice filter
- Status: fixed
- First seen: 2026-12-19
- Symptom: issue for `godmode-opencode.service`: `ssh-agent: error: uid mismatch: peer euid <n> != uid <n>` (3 lines).
  The God Mode agent (user dev) started its own ssh-agent and then used it through `sudo -u` another user; ssh-agent
  correctly refused the foreign peer. The agent switched to another key by itself; nothing in the homelab was affected.
- Root cause: `watcher.py` skips entries with `_SYSTEMD_SLICE=dev.slice` or `_UID=1100` (commit c302519), but
  `FIELDS` (the `journalctl --output-fields` list) did not request `_SYSTEMD_SLICE` or `_UID`, so both were always
  missing and the filter never matched. Every error-looking line from the dev sandbox was still filed.
- Fix: add `_SYSTEMD_SLICE,_UID` to `FIELDS`. Dry run over 3 h: 62 more dev-sandbox entries ignored, the godmode
  hit gone. A failing or restart-looping `godmode-opencode.service` is still reported (failed_units/restarts).
- Prevention: when a filter reads a journal field, the field must be in `FIELDS`; test with
  `homelab-log-watcher --dry-run --since -3h` and compare the `ignored=` count.
- Related: complaint 20261219-211111-b57d, docs/log-watcher.md, docs/devenv.md

## D-20261219-1 Leakwatch flags Octo as oversize (about 1.4 GiB anon, flat)
- Status: mitigated
- First seen: 2026-12-13 (flag), diagnosed 2026-12-19
- Symptom: `homelab-leakwatch` flag `oversize` for `podman-octo.service`: anon memory 1412 MiB median, p10 = median,
  flat for 6 h (threshold 512 MiB), no OOM kills.
- Root cause: not a leak. Octo is a Rust binary using glibc malloc (`MALLOC_ARENA_MAX=2`). About 800 MiB is in the
  main brk heap and ~600 MiB in the second arena. Memory rises in steps during activity (480 -> 750 -> 940 -> 1170 ->
  1220 -> 1480 MiB over the first ~36 h of the run) and then plateaus; in earlier runs it fell back from ~1.1 GiB to
  ~0.3-0.5 GiB. Upstream caches are bounded (cover art 256 MiB by bytes, Apple catalog 32 MiB, the rest by entry
  count with TTLs), and glibc keeps the high-water mark of the brk heap. Not profiled (no restart outside the
  maintenance window; stripped binary), so the split between caches and allocator retention is not measured.
- Fix: `podman-octo.service` added to `homelab.leakwatch.bigUnits` in `modules/apps/music/octo.nix` (size rule only).
- Prevention: leakwatch growth and OOM checks still apply to Octo. Proposed for a maintenance window: a container
  memory guard (`--memory=2g`, ~35% above the highest observed level) so a real runaway is contained; not pushed now
  because changing the container options restarts Octo on deploy.
- Related: docs/leakwatch.md

## D-20261218-2 GitOps unit failed on a single GitHub connection timeout
- Status: fixed
- First seen: 2026-12-18
- Symptom: log-watcher issue `homelab-gitops.service: unit entered failed state` (exit 128), log line
  `fatal: unable to access 'https://github.com/...': Connection timed out after 300043 milliseconds`.
- Root cause: one `git fetch` in `modules/base/gitops.nix` hit a 5-minute connect timeout during a short network
  blip; the script had no retry, so the oneshot failed. GitHub was reachable again a minute later and the next
  timer run was fine.
- Fix: the fetch is tried up to 3 times (each attempt capped at 90 s, 30 s apart); the unit fails only when all
  attempts fail.
- Prevention: a real outage (all 3 attempts fail) still fails the unit and is reported by the log watcher.
- Related: complaint 20261218-163146-47cc

## D-20261218-1 Log watcher files an issue when Octo's fpcalc cannot decode a preview copy
- Status: fixed
- First seen: 2026-12-18
- Symptom: log-watcher issue `audio_fingerprinter: fpcalc gave no raw fingerprint for .../preview-copies/scratch/... (exit 2): ERROR: Could not open the input file (Invalid data found when processing input)`.
- Root cause: Octo fingerprints a temporary preview copy that is not a decodable audio file (truncated or bad
  source); the copy is already gone. A content problem, not a service one; the existing ignore regex only covered
  the older "fpcalc could not decode" wording. One occurrence in 7 days, octo stays active.
- Fix: regex in `modules/base/log-watcher/ignore.txt` for this wording, limited to fpcalc's decode errors.
- Prevention: other fpcalc failures (binary missing, crash) and other octo errors are still reported.
- Related: complaint 20261218-152030-1c53

## D-20261217-1 Log watcher files an issue for every SSH session closed by a reboot
- Status: fixed
- First seen: 2026-12-17
- Symptom: log-watcher issue `sshd-session: error: mm_reap: child terminated by signal 15`.
- Root cause: the planned nightly reboot (GitOps, 01:14) stopped an open SSH login session; systemd sends SIGTERM
  to the session and sshd's privsep monitor logs that at level error. Harmless; it was the only occurrence in 30 days.
- Fix: regex for exactly signal 15 in `modules/base/log-watcher/ignore.txt`.
- Prevention: other signals (a crash or SIGKILL of an sshd child) are still reported.
- Related: complaint 20261217-011938-8a92

## D-20261216-2 Smoke test warns about a missing Rauthy backup on a fresh instance
- Status: fixed
- First seen: 2026-12-16
- Symptom: smoke WARN `rauthy.backup`: "no Hiqlite backup younger than 2 days" right after Rauthy was enabled.
- Root cause: the dataset `rpool/apps/rauthy` was created at 03:15, after that night's 02:30 Hiqlite backup slot;
  the backup cron had started (`hiqlite::backup: Backup cron task started`) but had not had a slot yet. The check had
  no grace period for a new instance.
- Fix: `rauthy.backup` in `scripts/smoke-test.sh` passes (with a note) while the dataset is younger than the 2-day
  window and still WARNs after that if no backup file exists.
- Prevention: a missing backup on an instance older than 2 days is still reported.
- Related: complaint 20261216-035007-e016

## D-20261216-1 Smoke test says backup timers "never ran yet" after every reboot
- Status: fixed
- First seen: 2026-12-16
- Symptom: smoke WARN `backup.timer.authentik` (and immich, vaultwarden): "timer active but service never ran yet",
  although the 02:30 dumps finished successfully that night.
- Root cause: the nightly update rebooted at 03:32. `timer_check` in `scripts/smoke-test.sh` reads the last run
  from `systemctl show` (ExecMainExitTimestamp / InactiveEnterTimestamp), which systemd keeps in memory only, so
  every once-a-day timer looks like it never ran until its next run after a reboot.
- Fix: `timer_check` falls back to the journal (PID 1's success / failure messages for the unit, across boots) for
  the last run time and result when systemd has no state for the current boot.
- Prevention: the check still WARNs when the journal has no run at all, and FAILs if the last journaled run failed.
- Related: complaint 20261216-034930-e590

## D-20261215-43 slskr is not a drop-in for slskd yet: transfer states differ from slskd's
- Status: open
- First seen: 2026-12-16
- Symptom: with slskr on the forwarded Soulseek port 6874 (D-20261215-40) searches find 97 to 181 peers and a small
  download completes, but the transfer state API says `Completed` where slskd says `Completed, Succeeded`, and a
  cancelled transfer shows `Cancelled` where slskd says `Completed, Cancelled`.
- Root cause: slskr 0.2.108 (pre-1.0) does not use slskd's flag-style state strings; no setting changes this. Octo and
  the cellarr Slskd client decide success by the `Succeeded` flag of the state, so with slskr every Soulseek download
  would count as failed (and a cancelled one would never look finished), and Octo would fall back to YouTube.
- Fix: none in this repo. Rolled back on 2026-12-16 (slskd runs again on 6874; slskr stays as the outbound-only trial
  on 6875). `scripts/slskr-cutover-test.sh` (search, one small free download, API shapes) stays for the next try.
- Prevention: re-run the script when slskr is updated; a cutover also needs a state-string check against Octo's and
  cellarr's readers (or an upstream fix / a compatibility shim). A second forwarded port would allow running both.
- Related: docs/slskr.md, D-20261215-40

## D-20261215-9 Octo found nothing outside the library: Last.fm rejects the key, Deezer fallback never used
- Status: mitigated
- First seen: 2026-12-13
- Symptom: Octo search returned only library songs ("External search ... -> 0 placeholder songs"); a song that
  exists on Deezer could not be found.
- Root cause: Last.fm answers every call with 403 (error 33, key owner needs Pro). Octo treats a fast error as an
  answer with no songs and only falls back to Deezer's search when Last.fm is slow (SEARCH_LASTFM_WAIT_MS, default
  1000 ms).
- Fix: Octo setting `Subsonic.SearchLastFmWaitMs = 1` in /srv/apps/octo/config/settings.json (hot-reloaded, no
  restart; settings.json outranks the environment). Searches now take their outside songs from Deezer.
  Second cause, 2026-12-16: apps that ask for 12 songs or fewer (type-as-you-go search) only get library songs
  (`SearchLibraryOnlyUpTo`, default 12); set `Subsonic.SearchLibraryOnlyUpTo = 0` the same way.
- Prevention: none yet; Last.fm radio/discovery stay broken until the key is replaced or Last.fm is dropped
  (owner decision, complaint 20261213-032222-aac2). If the settings file is reset, set the key again.
- Related: docs/doctor.md D-20261215 entries; Octo README "Configuration sources"
## D-20261215-61 Authentik memory footprint: Rauthy production module prepared (disabled)
- Status: open (module written, not deployed; closes when the first app runs on Rauthy)
- First seen: 2026-12-12
- Symptom: Authentik (server + worker) holds about 0.5 GiB RSS and more with swap on a host that has little free memory.
- Root cause: heavy Python stack by design (D-20261214-1); the owner decided on 2026-12-15 to replace it with Rauthy.
- Fix: `modules/apps/rauthy.nix` (option `homelab.rauthy.enable`, default false, declares nothing while off): container,
  Hiqlite on `rpool/apps/rauthy` (covered by the recursive sanoid and syncoid jobs), vhost `id.<domain>` without forward
  auth but with CrowdSec log and rate limit, sops keys under `rauthy/` (names in `secrets/README.md`), smoke checks
  `rauthy.*` (SKIP while disabled), cutover runbook in `docs/authentik-replacement.md` section 8. Evaluated with the option
  false and true; the assertion refuses to enable it without the dataset in `disko.nix`.
- Prevention: the runbook order (dataset, sops keys, enable, passkey by the owner, then one app) and the smoke checks.
- Related: D-20261215-60, D-20261213-5, docs/authentik-replacement.md, docs/rauthy-trial.md

## D-20261215-60 Rauthy trial verification script: 8 FAIL although the trial was healthy
- Status: fixed
- First seen: 2026-12-15
- Symptom: `scripts/rauthy-trial-setup.sh` gave 3 PASS and 8 FAIL (no issuer, endpoints missing, clients and test user
  not found, forward auth token step failed).
- Root cause: the bootstrap files WERE applied (journal: 1 API key, 2 clients, users migrated; the API key and the
  password grant work). The script itself was wrong: root's PATH has no `jq`, so every jq-parsed check came out
  empty. Two real mismatches behind that: with `PROXY_MODE=true` Rauthy builds issuer and redirects with https
  (`https://localhost:18444/auth/v1/`) although the loopback proxy is plain http, and a tampered bearer token
  gets HTTP 400 (not 401/403).
- Fix: the script finds jq (PATH, system profile, Nix store) or fails with a clear prerequisite line; the issuer
  check compares host and port and accepts https; 400 counts as a refusal. No trial reset is needed. Result: all
  checks pass (failed=0).
- Prevention: the script states its prerequisite explicitly; `docs/rauthy-trial.md` notes that the browser flow
  cannot work on the http trial (https issuer), only on the production instance.
- Related: D-20261213-5, D-20261215-1, docs/rauthy-trial.md

## D-20261215-40 slskr received no Soulseek search responses (peer port not forwarded), test on 6874
- Status: mitigated
- First seen: 2026-12-15
- Symptom: slskr was logged in to Soulseek but got no search responses and could not serve peers.
- Root cause: slskr listened on 6875, but AirVPN forwards only 6874 (`openVPNPorts` in `vpn.nix`), which slskd held, so slskr was outbound-only.
- Fix: test commit: `homelab.music.slskd.enable = false` (new option, the slskd unit is not defined, state and sops secrets kept) and slskr `listenPort = 6874`. Smoke test reports the slskd checks as WARN `off by design` while slskd is off (no false FAIL or complaint). Revert the commit to roll back (docs/slskr.md "Cutover and rollback").
- Prevention: both services cannot bind 6874 (slskd is not defined); smoke checks `unit.slskr`, `vpn.proc.slskr`, `vpn.port.6874` cover the replacement.
- Related: docs/slskr.md

## D-20261215-8 OpenCode agent had no homelab rules: escaped its limits and ran unmanaged services
- Status: fixed
- First seen: 2026-12-11
- Symptom: the God Mode/OpenCode agent restarted a VM outside dev.slice with sudo systemd-run (no memory cap) and
  started an unmanaged smbd; complaints 20261211-192858-7094, 20261211-192951-c54d.
- Root cause: OpenCode does not read CLAUDE.md, and none of its instruction files carried the homelab rules.
- Fix: /srv/dev/AGENTS.md (root-owned, backend-neutral homelab policy for dev agents, devenv.nix) and
  godmode-setup adds it to OpenCode's `instructions` on every start (godmode.nix).
- Prevention: the policy file is reinstalled and re-listed on every start; it cannot be edited by user dev.
- Related: docs/devenv.md, docs/godmode.md

## D-20261215-22 net.listen-extra: systemd-resolved listening for LLMNR/mDNS on all interfaces
- Status: fixed
- First seen: 2026-12-11
- Symptom: smoke WARN `net.listen-extra` "unexpected non-loopback listeners: 5355(systemd-resolve)" (UDP 5353 mDNS too).
- Root cause: systemd-resolved defaults to LLMNR and mDNS on; nothing here uses either (no avahi, DNS comes from the
  router), and they answer any host on the LAN.
- Fix: `services.resolved.settings.Resolve` LLMNR and MulticastDNS off (`modules/base/networking.nix`).
- Prevention: `net.listen-extra` keeps reporting any new non-loopback listener.
- Related: smoke issue 20261211-132026-4739

## D-20261215-5 SFTPGo logged an error on every Authentik restart
- Status: fixed
- First seen: 2026-12-12
- Symptom: sftpgo.service logged `could not start HTTP server: oidc: unable to initialize provider ... 502/503` after
  each deploy or nightly image update, the log watcher filed an issue each time, then SFTPGo came up on its retry.
- Root cause: D-20261212-1 made SFTPGo retry, but each failed attempt still logs an error and exits; Authentik is
  restarted by the same switch, so the first attempts always hit 502/503.
- Fix: `ExecStartPre` waits (quietly, up to 10 min) for Authentik's OIDC discovery document before SFTPGo starts;
  after the timeout it starts anyway and the existing `Restart=on-failure` still applies (modules/apps/files.nix).
- Prevention: the unit only reports a failure when Authentik stays down for more than 10 minutes.
- Related: D-20261212-1

## D-20261215-4 Containers killed on every stop were filed as "unit entered failed state"
- Status: fixed
- First seen: 2026-12-12
- Symptom: after every deploy or image update the log watcher filed "unit entered failed state" for
  podman-notesnook-monograph, podman-lucida-solver, podman-bgutil-provider, podman-octo-sonic and
  podman-authentik-worker (about 20 issues); the units were running again a second later. Notesnook's `bun` also
  left a core dump each time (segfault on SIGTERM).
- Root cause: these containers do not stop on SIGTERM (node/python as PID 1 ignore it, bun segfaults, octo-sonic is
  paused by gaming mode), so podman or systemd killed them. Exit 137, 139, 143 or SIGKILL is not a success exit
  status for the unit, so the stop counted as "Failed with result 'exit-code'". Not a fault of the apps.
- Fix: modules/apps/container-stop.nix sets `SuccessExitStatus` (137 139 143 SIGKILL SIGTERM) on those five units. The
  bun core dump itself is an upstream shutdown crash and only happens while stopping.
- Prevention: a crash while running is unchanged (the unit still restarts, `Restart=always`); add new
  SIGTERM-resistant containers to the list in that file.
- Related: complaints "unit entered failed state" for these five units; D-20261210 notes on bun cores

## D-20261215-7 Harmless app noise (Navidrome client disconnects, Wolf teardown, bun stop crash) filed as issues
- Status: fixed
- First seen: 2026-12-11
- Symptom: issues and push notifications for Navidrome "Error sending transcoded file ... broken pipe", "already
  scanning", "Error retrieving albums ... context canceled", Wolf EGL BAD_DISPLAY / "future has already been
  retrieved" at stream end, and core dumps of bun (notesnook-monograph) while it is stopped.
- Root cause: client disconnects and teardown paths logged at level error; bun segfaults on SIGTERM (upstream).
  None of them affect the service (verified: no restarts, services working, one-offs at stream end or deploys).
- Fix: precise ignore rules with reasons in modules/base/log-watcher/ignore.txt (tested against sample lines and
  against non-matching failures).
- Prevention: a dead service still shows as a failed or restarting unit, which is not ignored.
- Related: owner request 2026-12-15 "harmless noise should not notify me"; docs/log-watcher.md

## D-20261215-21 Smoke test findings: sg_turs missing in the scheduled run, dash without rate limit, seed-apply wording
- Status: fixed
- First seen: 2026-12-11
- Symptom: `disk.ready` "sg_turs not available" (scheduled run only), `caddy.ratelimit` on 13 of 14 routes,
  `retention.seed-apply` WARN "no APPLIED line", and an unmanaged smbd listener only visible as a port number.
- Root cause: (1) `homelab-smoke-scheduled` builds its own PATH without `sg3_utils` and has no nix to re-exec under.
  (2) the dashboard vhost defines its own access log, so it is not in `homelab.security.rateLimitedHosts` and got no
  `rate_limit`. (3) `seed-reaper.timer` is not started while `homelab.music.migration.active` (writers paused by
  design); the unit itself has `APPLY=1`, so the check could not tell design from fault. (4) SMB had no check of its own.
- Fix: `sg3_utils` in the scheduled PATH; `rate_limit` (same 100/s, burst 200 per client IP) on the dashboard vhost;
  `retention.seed-apply` says "off by design" when the timer is held back and the unit has APPLY=1, otherwise it
  reports unit APPLY and timer state; new WARN `net.smb-undeclared` (139/445 listening without a declared smbd unit).
- Prevention: the checks above.
- Related: smoke issues 20261211-073948-ab10, 20261211-132038-900b, 20261212-060914-71f2

## D-20261215-20 Log watcher filed issues for Wolf stream start-up noise and for dev sandbox experiments
- Status: fixed
- First seen: 2026-12-10
- Symptom: ~100 issues from `Wolf<App>_*` containers (libseat/DRM session, xwayland BadWindow,
  swapchain, assign-cgroups D-Bus) and from the God Mode agent's experiments (swaytest, run-p*-i*.service, Vulkan
  loader, smbd lines in godmode-opencode.service, a qemu OOM kill at the dev.slice cap).
- Root cause: the nested sway in each Wolf container tries a DRM seat first and falls back to the Wayland backend;
  Xwayland races and Steam's cgroup helper log at error level on every stream, streaming works. The dev sandbox
  output is the agent's own trial and error; `is_transient()` could not recognise `run-p*-i*.service` once the unit
  had exited.
- Fix: precise regexes in `modules/base/log-watcher/ignore.txt` (sway's "Unable to create backend" and failed
  units are not matched); log lines from dev.slice / uid 1100 are not findings (`watcher.py`: failures and restart
  loops of persistent units are still reported); `run-pN-iN.service` names count as transient; the qemu OOM kill.
- Prevention: `homelab-log-watcher --dry-run --since -3h` after a change. A real compositor failure still shows as
  a failed Wolf unit or a missing stream.
- Related: the Wolf and dev sandbox issues of 2026-12-10..14, `sudo` audit lines were already covered (D-20261214-4)

## D-20261215-6 Gaming mode froze immich-machine-learning: worker timeout, SIGKILL and python core dumps
- Status: fixed
- First seen: 2026-12-11
- Symptom: immich-machine-learning logged `CRITICAL WORKER TIMEOUT` and `Worker (pid) was sent SIGKILL! Perhaps out of
  memory?` after nearly every game stream, with python/gunicorn core dumps (SIGABRT); immich-server logged "Unable to run job
  handler (Ocr ...): Machine learning request failed for all URLs" for uploads made while it was frozen.
- Root cause: gaming mode listed the unit in `pauseServices` and froze its cgroup (cgroup freezer). gunicorn's master
  watches the worker heartbeat; after the thaw the heartbeat was hours old, so the master killed the worker (no memory
  problem: MemoryPeak about 1.8 GB, no kernel OOM).
- Fix: immich-machine-learning moved from `pauseServices` to `deprioritizeServices` (keeps running at CPU/IO weight 1, never
  frozen), declared in modules/apps/immich.nix; docs/gaming.md updated.
- Prevention: only batch jobs without a watchdog may be frozen (note in docs/gaming.md). The log-watcher `while-frozen`
  rules for this unit become unused but are harmless.
- Related: complaints about immich-machine-learning SIGKILL, gunicorn core dumps and immich-server upload job errors

## D-20261215-3 GitOps deploys blocked by an agent's work in the live clone
- Status: fixed
- First seen: 2026-12-15
- Symptom: `homelab-gitops.service` failed with "the clone has uncommitted changes" (log-watcher issue).
- Root cause: two causes in a row. (1) At 06:20 an interactive session had an uncommitted edit in the live clone
  for about 30 s (committed and pushed at 06:21; a one-off). (2) Claude Code subagents run with worktree isolation
  create `.claude/worktrees/<agent>` in the live clone. The repo did not ignore it, so `git status --porcelain`
  stayed dirty and every timer run failed until the subagents ended.
- Fix: `.gitignore` ignores `.claude/worktrees/` and `.claude/settings.local.json`. The live clone got the same
  lines in `.git/info/exclude` so this fix itself could be pulled.
- Prevention: the gitops dirty-clone check still fails loudly for real uncommitted edits. Agent scratch paths go in
  `.gitignore`.
- Related: complaint 20261215-062211-1a55

## D-20261215-2 ZFS ARC ceiling stuck at the gaming value (2 GiB) after gaming mode ended
- Status: fixed
- First seen: 2026-12-15
- Symptom: `zfs_arc_max` was 2 GiB with gaming mode off (smoke WARN `zfs.arc-cap`, owner complaint "ZFS's cap is low");
  the boot value is 8 GiB.
- Root cause: `homelab-gaming` restored the ceiling to the value it read when gaming mode switched on. Once a restore
  was missed, the next session read 2 GiB as the "original" (and the enter step skips saving it when the current
  value is not above the gaming target), so every later exit left it at 2 GiB.
- Fix: leave() restores the boot value from `zfs.zfs_arc_max=` on the kernel command line (falls back to the saved
  value); runtime value reset to 8 GiB by hand.
- Prevention: smoke check `zfs.arc-cap` (already reports a wrong ceiling).
- Related: complaints 20261215-061742-289d, the `zfs.arc-cap` smoke issue

## D-20261215-1 CrowdSec could not read the Rauthy trial access logs
- Status: fixed
- First seen: 2026-12-15
- Symptom: crowdsec.service logged "Error setting up tail for /var/log/caddy/access-rauthy-trial-{app,ui}.log ...
  permission denied" at startup (log-watcher issue).
- Root cause: the two loopback trial sites set `output file` without `mode`, so Caddy created the files with its
  default 0600. CrowdSec acquires `access-*.log` as user crowdsec (group caddy) and needs 0640, which every other
  site sets explicitly.
- Fix: `mode 0640` and `format json` for both trial site logs (modules/apps/rauthy-trial.nix); the two existing
  files chmodded to 0640 at runtime (no data touched).
- Prevention: any new Caddy site with its own `logFormat` must set `mode 0640` (pattern in modules/apps/security.nix).
- Related: D-20261213-4, docs/rauthy-trial.md

## D-20261214-4 sudo audit line of the God Mode agent filed as an error
- Status: fixed
- First seen: 2026-12-14
- Symptom: log-watcher issue for `godmode-opencode.service`: a line "dev : PWD=/srv/dev ; USER=root ; COMMAND=ssh ...".
- Root cause: sudo logs every allowed command (priority notice) into the journal of the calling unit. The God Mode
  agent ran a remote command whose text contained a `grep -iE "...|ERROR|..."` pattern, and the bare word ERROR matched
  the watcher's `ERR_PATTERNS`. Not an error: the service was active and nothing failed.
- Fix: `modules/base/log-watcher/ignore.txt` ignores sudo's allowed-command audit form (`<user> : [TTY=.. ;] PWD=.. ;
  USER=.. ; COMMAND=..`). Denials ("command not allowed", "incorrect password attempts") have a reason before TTY/PWD
  and are still reported.
- Prevention: regex tested against allowed and denied samples; `homelab-log-watcher --dry-run --since -3h` files nothing.
- Related: complaint 20261214-211054-ca7b, docs/log-watcher.md

## D-20261214-3 Core dump of a Moonlight client in the dev sandbox filed as an issue
- Status: fixed
- First seen: 2026-12-14
- Symptom: log-watcher issue for `systemd-coredump@...`: "Process (.moonlight-wrap) of user 1100 dumped core".
- Root cause: a Moonlight client (moonlight-qt 6.2.0) was started by hand as the `dev` sandbox user on the headless
  server. Qt's eglfs/KMS platform plugin found no usable display and called qFatal() in `QEglFsKmsIntegration::platformInit`
  (SIGABRT before any window opened). One run, no homelab unit involved; Wolf (the streaming host) was unaffected.
- Fix: `modules/base/log-watcher/ignore.txt` ignores core dumps of `.moonlight-wrap` for uid 1100 only.
- Prevention: other dev-sandbox crashes and any Moonlight crash under another uid are still reported.
- Related: complaint 20261214-205748-14e6

## D-20261214-2 Smoke test called a running timer job stale after a gaming pause
- Status: fixed
- First seen: 2026-12-14
- Symptom: smoke WARN `timer.music-opus-convert`: "last run 2h ago (expected within 2h)" right after a game stream ended.
- Root cause: gaming mode stops the timers of its `pauseServices` jobs while a stream runs (here about 2 h). When the
  stream ended, the timer started a conversion at once, and the scheduled smoke run checked while it was still running.
  `timer_check` read `ExecMainExitTimestamp`, which still held the previous run's exit time, so the age was just over 2 h.
- Fix: `timer_check` in `scripts/smoke-test.sh` reports a oneshot service that is still `activating` as PASS
  ("run in progress") with its start time.
- Prevention: covers every `timer_check` job, not only this one.
- Related: complaint 20261214-204151-41b7, `modules/apps/gaming.nix` (`pauseServices`)

## D-20261214-1 Leakwatch flagged Authentik server as oversize
- Status: fixed
- First seen: 2026-12-14
- Symptom: leakwatch flagged the Authentik server container as `oversize` (median about 645 MiB anon over 5.5 h, threshold 512 MiB).
- Root cause: not a leak. The server runs gunicorn with `preload_app` and the default 2 web workers; master and each worker hold about 170-180 MiB private plus shared copy-on-write pages, about 700 MiB total with the Go server. Earlier runs plateaued at 370-490 MiB and fell back when workers were recycled by `max_requests` (1000).
- Fix: `podman-authentik-server.service` added to `homelab.leakwatch.bigUnits` (size rule only; growth and OOM rules still apply). Optional saving of about 200 MiB: `AUTHENTIK_WEB__WORKERS=1` (owner decision, auth service).
- Prevention: the growth rule still catches a real leak in this unit.
- Related: `docs/leakwatch.md`

## D-20261213-6 Smoke test called a fail-closed Authentik outage a "header trust problem"
- Status: mitigated (message fixed; the outage itself is owner-driven and still open)
- First seen: 2026-12-13
- Symptom: smoke FAIL `auth.dash.spoof`: "forged X-Authentik-Username got HTTP 502 (header trust problem)". Every
  forward-auth host answered 502 with and without forged headers.
- Root cause: Authentik was not running. At 17:09 a God Mode (`dev` user) session stopped about 28 services
  (Authentik, Vaultwarden, Immich, Navidrome, notesnook, downloaders, dashboard, systemd-oomd) to free RAM for a game
  experiment and wrote `/srv/dev/wolf/maintenance-restore.sh` to bring them back. Caddy's forward_auth then fails
  closed (502), which is safe. Headers were never trusted. The check printed "header trust" for any non-3xx/401 code.
- Fix: `auth.<host>` and `auth.<host>.spoof` now report a 5xx as "Authentik unreachable, forward auth fails
  closed" with the Authentik unit state. Services were NOT restarted by the auto-fix because the stop was the
  owner's session's deliberate choice and its run was still going.
- Prevention: the clearer detail points straight at the stopped unit. Open: sessions that stop core services
  should restore them at the end or say so where the owner can see it.
- Related: complaint 20261213-225648-2dff

## D-20261213-5 Rauthy trial container panics at startup
- Status: fixed
- First seen: 2026-12-13
- Symptom: podman-rauthy-trial restart loop; trial sites answer 502.
- Root cause: the module set SMTP_URL to a dead local address to "disable" mail; Rauthy 0.38.3 then requires an SMTP
  username and password and panics (rauthy_config.rs validate_smtp). The module was written from docs without a run.
- Fix: SMTP_URL removed; with no URL Rauthy skips mail.
- Prevention: trial modules get a first start in isolation (as done for slskr in D-20261213-3) before the deploy.
- Related: docs/rauthy-trial.md

## D-20261213-4 Caddy reload failed for the Rauthy trial sites
- Status: fixed
- First seen: 2026-12-13
- Symptom: two deploys rolled back with "Failed to reload caddy.service" (opening a site's access log: permission
  denied); Caddy kept the old config, public sites stayed up.
- Root cause: the agent ran `sudo caddy validate` on the new Caddyfiles to check them. Validation opens the log
  writers, so it created the new sites' log files empty, owned by root with mode 0600; the caddy user could then not
  open them on reload. (Renaming the logs did not help because the second validation recreated them as root.)
- Fix: removed the empty root-owned files; explicit log names for the loopback trial sites kept (756e571).
- Prevention: validate Caddyfiles as the caddy user (`sudo -u caddy caddy validate ...`) or with `caddy adapt`
  (no log writers), never as root. TODO: a smoke check that no file in /var/log/caddy is owned by root.
- Related: docs/rauthy-trial.md

## D-20261213-3 slskr trial failed to start; every GitOps deploy rolled back
- Status: fixed
- First seen: 2026-12-13
- Symptom: the deploy that enabled the slskr trial failed ("failed to bind 0.0.0.0:5031: Address in use"); GitOps
  rolled back and retried every few minutes, each time reloading Caddy, nftables and the VPN namespace.
- Root cause: slskr's slskd-compatibility layer inherits slskd's default HTTPS listener (all interfaces, port 5031),
  which collided with the trial's own HTTP bind on 5031. The module was written from the config source without a run.
- Fix: SLSKD_NO_HTTPS=true (e6982d2); the next deploy still failed with the same error, so the web port moved
  from 5031 (slskr's own default HTTPS port, confirmed by running the binary in an isolated namespace) to 5041.
  GitOps timer paused by hand during both failures.
- Prevention: TODO: GitOps should stop retrying the same failing commit (back off after one rollback and file a
  complaint) instead of re-switching every run.
- Related: docs/slskr.md

## D-20261213-2 Stale Wolf stream session keeps gaming mode active
- Status: open
- First seen: 2026-12-13
- Symptom: gaming mode stayed active for hours with nobody playing, so background jobs, updates and heavy work stayed paused.
- Root cause: a Wolf stream session that was never closed (client gone, no game running) still counts as an active stream.
- Fix: mitigated by ending the session by hand. No code change yet.
- Prevention: TBD. Gaming mode should leave when a session is idle with no game container running and the GPU idle for a set time, and the smoke test should WARN when gaming mode has been active longer than N hours.
- Related: `docs/gaming.md`

## D-20261213-1 Old pool import failed at boot, music overlay missing
- Status: fixed
- First seen: 2026-12-12
- Symptom: the old pool was not imported at boot, so the read-only music overlay on the library path was missing.
- Root cause: `homelab-spindown-idle` stopped the old pool's SAS disk in the middle of its import. SAS disks do not start themselves again.
- Fix: 905dece (music-migration spins up stopped SAS disks and retries the import), acd1af2 (a stopped SAS disk can no longer break a pool import).
- Prevention: `homelab-disks-ready` before imports, a ZFS-label guard in the spindown job (never stops a disk that carries a pool label), smoke check `disk.ready`.
- Related: `docs/music-cutover.md`, `docs/storage.md`

## D-20261212-4 Notesnook Android client loops on SSE 401
- Status: open
- First seen: 2026-12-12
- Symptom: the Android client repeatedly gets 401 on the SSE (live update) endpoint while normal sync works.
- Root cause: not found yet.
- Fix: none yet.
- Prevention: none yet.
- Related: complaint 20261212-053537-74a6

## D-20261212-3 Leakwatch never flagged a large steady unit
- Status: fixed
- First seen: 2026-12-12
- Symptom: a container unit sat at 1.2-1.4 GB for days and was never flagged.
- Root cause: the detector only knew growth; a big unit that does not grow never matched.
- Fix: 9464f98 (oversize rule), f2d2a0e (transient `systemd-run` units are never flagged as oversize).
- Prevention: units that stay above the size threshold are flagged and diagnosed like growing ones.
- Related: `docs/leakwatch.md`

## D-20261212-2 Tracked Python bytecode dirtied the clone
- Status: fixed
- First seen: 2026-12-12
- Symptom: `git status` showed modified `__pycache__` files after every Python run, which blocks GitOps deploys ("clone has uncommitted changes").
- Root cause: bytecode files were committed to the repo.
- Fix: 4c93335 (untracked the leakwatch bytecode).
- Prevention: `__pycache__` is ignored; GitOps reports a dirty clone.
- Related: `modules/base/gitops.nix`

## D-20261212-1 SFTPGo exited at boot when Authentik was not ready
- Status: fixed
- First seen: 2026-12-12
- Symptom: SFTPGo (WebDAV) was down after boot.
- Root cause: Authentik's OIDC discovery answered 502 while it started; SFTPGo exited on the failed discovery and had no restart policy.
- Fix: 9287883 (ordering after Authentik plus `Restart=on-failure`, retries until discovery answers).
- Prevention: unit restarts by itself; the log watcher files failed units.
- Related: `modules/apps/` files module
