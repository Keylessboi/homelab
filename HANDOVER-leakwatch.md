# Handover: memory-leak watch (written when the laptop session ended)

## Done and on master (commit 02c55c3, built on the server for full + base configs, CI green)
- `modules/base/maintenance.nix` (commit 812eb38): `homelab.maintenance.window.{start,end}` (01:00-05:00 local), `homelab-maintenance-window [--quiet]`, AGENTS.md section.
- `modules/base/leakwatch.nix` + `modules/base/leakwatch/{leakwatch.py,diag.py,redact.py,ghpost.py,diag-prompt.md}`:
  sampler (anon memory per system service; podman containers via libpod scope found through conmon `-c <id>`),
  detector (Theil-Sen growth >=200 MiB and >=25%, tau>=0.8, r2>=0.85, max step <=25% of rise, >=24 h run, restart resets, OOM kills from journal),
  queue -> `homelab-leakdiag` (agent run like autofix, profiling tools from Nix in PATH), `draft-save` with deterministic redaction,
  gated auto-post (`autoPost.enable` default true), ntfy, dashboard card "Upstream drafts" (admin-only, /api/leaks, POST /api/leaks/{post,discard} with Origin CSRF),
  smoke checks, docs/leakwatch.md, README/AGENTS/secrets README entries.
- Verified locally with synthetic series (10 patterns: only steady + noisy-steady flag), redaction idempotent, draft-save gating, dashboard leaks() function.

## NOT verified yet (do these next)
1. GitOps deploy: at handover, deployed hash was still 3bf4e9f; master had 35bab12 on top of mine and CI was pending. Run `sudo systemctl start homelab-gitops` until `/var/lib/homelab-gitops/deployed` includes 02c55c3. Not while the owner is gaming (`homelab-gaming-mode status`, `WolfSteam_*` container).
2. Live: `systemctl status homelab-leakwatch.timer`; `sudo systemctl start homelab-leakwatch`; `sudo homelab-leakwatch status`; check samples contain `podman-*.service` entries with real container memory (not ~1 MB conmon) and units have InvocationIDs; `LEAK_VERBOSE=1 sudo homelab-leakwatch detect --no-queue` must not need tuning, just report what it finds (run unassisted; do NOT tune thresholds/ignore lists toward or against any app).
3. Dashboard: card renders; `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8097/api/leaks` = 403 without headers, 200 with `X-Authentik-Username: x` and `X-Authentik-Groups: authentik Admins`; a foreign-Origin POST to /api/leaks/post = 403. Check dashboard still starts (64M MemoryMax, PYTHONPATH to the lib dir).
4. Dry test of diagnosis with a synthetic flag in a TEMP dir: `LEAK_STATE=/tmp/x homelab-leakwatch flag --unit demo.service --synthetic`, then run `homelab-leakdiag` with `LD_LEAK_STATE=/tmp/x` pointing at it (synthetic items run with `--no-push`; synthetic flags are never auto-posted). Must not post anything; clean up /tmp/x, worktrees (`git worktree prune`) and `/var/lib/homelab-leakdiag`.
5. Check `systemctl cat homelab-leakwatch.service` sandbox lets `systemctl start --no-block homelab-leakdiag` work (queue only fills on a real flag), and that the queue dir is writable by the agent user (tmpfiles).
6. `homelab-leakwatch detect` OOM journal regex (`-g "OOM killer|oom-kill"` with `-t systemd`) untested against a real OOM message.
7. Not done: opt-in temporary profiling options in Nix for specific runtimes (by design the agent adds them through the git flow when needed, in the window); .NET tools (dotnet-gcdump/counters) are not in nixpkgs.
8. Token: owner must add `github/UPSTREAM_ISSUE_TOKEN` (fine-grained PAT, Issues read/write on public repos) with `sops secrets/secrets.yaml`, then set `homelab.leakwatch.tokenSecret = true`. Never set the option before the key exists (activation breaks). Without it: drafts + ntfy, card shows "token not configured" + copyable text + new-issue link.

## Owner requirements (all of them)
- Goal: automatic leak detection -> agent diagnosis -> REDACTED upstream report. General: any systemd service or podman container, no app-specific code beyond the runtime-detection table in diag-prompt.md.
- The owner's original choice was "draft, I approve"; this was LATER CHANGED to AUTO-REPORT. Auto-post only when ALL: leak confirmed by the trend rule (not a drill), diagnosis confidence high, leaking code identified (file:line at installed version), deterministic redaction clean (changed nothing), duplicate search found nothing (if an upstream issue exists post a "+1 with data" comment instead), max one post per app per 30 days. Anything below that bar stays a draft for the owner's click (dashboard Post issue / Discard). Posted items show on the card with the link and go to ntfy. No token -> draft + ntfy. Never open/post issues yourself during testing.
- The diagnosis must find the EXACT leaking code: profile the live process with the runtime's tool (Go pprof, .NET gcdump/counters, Node heap snapshots x2 diffed, Python tracemalloc/memray, JVM jcmd/jmap, native heaptrack or jemalloc), diff two snapshots, map to upstream source at the installed version (read-only shallow clone), cite file:line + why, minimal patch when clear, report confidence and what could not be confirmed. Needing a restart/flags -> only via the normal git flow as an opt-in temporary profiling option, one app at a time.
- Maintenance window: `homelab.maintenance.window` (01:00-05:00 local). Restarts, profiling restarts and heavy work only inside it; outside it only diagnosis that needs no restart.
- Gaming rule: no heavy work, no deploys that restart Wolf, no profiling restarts while `homelab-gaming-mode status` is active or a `WolfSteam_*` container runs.
- Do NOT tune thresholds, ignore lists or tests toward or against any particular app; defaults come from general reasoning (documented in docs/leakwatch.md). The owner judges accuracy by whether the detector finds real leaks unassisted. Verify the pipeline with synthetic data, then let it run on real data.
- Redaction in code: hostnames (*.sandstorm.chat + config domain), IPs, usernames, paths under /srv /tank /oldtank /home, media names, secrets; the owner sees exactly what would be posted.
- Rules: never print secret values; no serials/public IPs/content names in tracked files; don't touch deepseek-god-mode, ~/.local/share/deepseek-god-mode, ~/.local/share/godmode-port, /tmp/gm-bench.lock, /srv/dev, devenv.nix; no firewall ports; test-build on the server before pushing (`git archive HEAD | ssh travis@192.168.1.67 tar -x -C /tmp/hbleak`, `nix build path:/tmp/hbleak#nixosConfigurations.<cfg>.config.system.build.toplevel --no-link`, both awesomemediaserver and -base); pull/rebase before push; commit as Keylessboi with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`; other sessions push to master too.
- Final report to the coordinator: commits, what is verified live, thresholds, anything unverified, owner action (the token).

## Notes
- Work was done in a private clone (`~/hl-leakwatch` on the laptop), because the shared `~/homelab` checkout has another session's uncommitted edits (smoke-test.sh, music-opus.py); a stash entry `stash@{0}` there holds an older copy of those edits plus my first maintenance files (safe to drop only after the other session confirms).
- Thresholds: window 72 h, min run 24 h, 200 MiB, 25%, tau 0.8, r2 0.85, step 25%, 10-min sampling, diag max 1/unit/7 d and 2/day, 90 min agent timeout.
