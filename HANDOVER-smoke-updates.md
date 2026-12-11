# Handover: scheduled smoke test, issue routing, auto-updates (wip/smoke-updates)

Written when the laptop session ended. This branch is NOT for master as is. Master already contains the finished
part 1 (commits c216739, 1a618ca, 35bab12; see "Done"). This branch adds only the unfinished update tooling:
`scripts/update-images.py` and `scripts/update-images.rules` (written, NEVER RUN to completion, untested).
Delete this file when the work is finished. Public repo: no secrets, serials, public IPs, content names.

## Rules (from the owner, keep them)
- Never print secrets/.env/private keys. No serials, public IPs, content names in tracked files or complaint text.
- Do not touch deepseek-god-mode, ~/.local/share/deepseek-god-mode, ~/.local/share/godmode-port, /tmp/gm-bench.lock,
  the dev sandbox (/srv/dev, devenv.nix). No heavy work or deploys while the owner is gaming.
- Do not fix the underlying issues (the music failures, qbit port forwarding, Authentik providers): only report them.
- Another agent works on leak detection (own clone ~/hl-leakwatch): small edits to shared files, `git pull --rebase`
  before every push, keep both sides on conflict. Do not delete other agents' files in ~/homelab.
- Test-build before pushing: `git archive $(git write-tree) | ssh travis@<server> tar -x -C /tmp/hbsmoke`, then
  `nix build path:/tmp/hbsmoke#nixosConfigurations.{awesomemediaserver,awesomemediaserver-base}.config.system.build.toplevel --no-link`.
- Commit: `git -c user.name="Keylessboi" -c user.email="Keylessboi@users.noreply.github.com" commit`, message ends
  with a blank line then `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Push to master, watch CI
  (`gh run list --repo Keylessboi/homelab -L 1`, `gh run watch`), GitOps deploys within 5 min
  (`sudo systemctl start homelab-gitops`; deployed hash: /var/lib/homelab-gitops/deployed).
- Note: use a clean clone/worktree (this one is ~/hl-smoke); ~/homelab had untracked files of another agent.

## Requirements and status

### 1. Scheduled smoke test (DONE on master, deploy NOT yet verified)
`modules/base/smoke-scheduled.nix`: timer ticks every 30 min; the unit runs `scripts/smoke-test.sh --scheduled
--results /var/lib/homelab-smoke/results.jsonl` when 6 h passed or a deploy settled; skips while gaming (status
active, or a WolfSteam_* container); niced/ioniced; a FAIL triggers one re-run after 2 min (transient filter).
`smoke-test.sh --scheduled` (light: no killswitch, no airvpn lookups, smartctl -n standby, report in
/var/lib/homelab-smoke/last.md) and `--results FILE` (JSONL, first line meta) exist. First deploy attempt failed
because the first commit lacked the flags (fixed in 1a618ca). The failed switch's rollback also failed on an empty
NIX_PATH; fixed with `--no-reexec` in gitops.nix (35bab12). STATE at handover: server still on deployed 3bf4e9f
(or later); check `cat /var/lib/homelab-gitops/deployed`, `journalctl -u homelab-gitops -n 40`, then deploy.

### 2. Issue routing (DONE on master, verified only offline with a fake complaints CLI)
`homelab-log-watcher --smoke RESULTS [--smoke-confirm RERUN]` (watcher.py `smoke_run`): every FAIL and every WARN
not "off by design"/TODO becomes a complaint (source smoke-test) + ntfy + autofix queue via the existing
file_issue/notify/enqueue; dedup per check name in state.json["smoke"]; WARN->FAIL files a new louder complaint and
supersedes the old; changed/worse detail (+25 % number, 5 h cooldown) adds a note + ntfy; auto-resolve on PASS;
wontfix respected; resolved-but-failing refiled after 24 h. Ignore list: `modules/base/log-watcher/smoke-ignore.txt`
(`ignore:`/`report-only:`), option `homelab.logWatcher.smokeIgnore`. report-only (no autofix) is preset for
`music.errors`, `qbit.connection`, `authentik.stale`.
STILL TO VERIFY LIVE after deploy: timer runs; issues filed once; second run dedups (unchanged=N); a temporary
synthetic check passes->fails->passes and auto-resolves (add a temporary check to smoke-test.sh or craft a results
file and run `homelab-log-watcher --smoke FILE`; remove afterwards).

### 3. Partial-failure convention (DONE on master, offline-tested regexes)
Final line `HOMELAB_RESULT failed=N [k=v ...]` (keys failed/failures/errors summed) or the generic fallback
(`DONE ... failed=N`, `finished ... 3 errors`) with N>0 files kind `result` from the journal scan. `music-opus.py`
emits it at the end of mirror and inplace runs. The finished transcode (failed=788) is before the journal cursor, so
it is reported by the smoke check `music.errors` (now says "788 files failed the migration transcode ... N entries in
errors.txt (owner decides)"). Docs: AGENTS.md section "Anything not working must be reported", docs/testing.md,
docs/log-watcher.md (done). autofix-prompt.md has a line for kinds smoke/result.

### 4. File the 3 current issues (NOT DONE; do after deploy)
Via the new path: `sudo systemctl start homelab-smoke-scheduled` (or run `sudo systemctl start
homelab-smoke-scheduled` after `rm /var/lib/homelab-smoke/last-start` is NOT needed; the first run is due
automatically). Expected complaints: `music.errors` (788 files failed, count + /var/lib/music-opus/errors.txt),
`qbit.connection` (firewalled), `authentik.stale` (stale providers, owner decides). Confirm with
`sudo homelab-complaints list --open` and that ntfy got them; only counts and the errors file path in the text.
Do not fix them.

### 5. Smoke check that the timer exists and is fresh (DONE on master)
`timer.smoke-scheduled` (smoke_fresh in smoke-test.sh): timer active, last real run within 14 h (gaming defers).

### 6. Nightly auto-updates (NOT DONE, design decided)
Owner follow-up: apps and system packages update automatically.
- Job runs on the SERVER (service as user travis, deploy key push) rather than GitHub Actions: this repo has SHA-256
  git objects (actions/checkout and git on the runner are doubtful) and pushes with GITHUB_TOKEN would not trigger
  check.yml, which GitOps requires. The server build also pre-warms the deploy build.
- Use `homelab.maintenance.window.{start,end}` (modules/base/maintenance.nix, default 01:00-05:00 local, tz
  America/New_York) and `homelab-maintenance-window --quiet` (exit 0 inside). Do not define another window.
  Timer ticks every 30 min inside the window; unit runs once per day (state file), skips when outside the window,
  when gaming, when an update commit is still undeployed, or when a revert marker commit is < 3 days old.
- Steps: fresh git worktree of origin/master; `nix flake update --flake path:<wt>`; `scripts/update-images.py --apply`;
  if no diff stop; build BOTH configs (`nix build path:<wt>#nixosConfigurations.awesomemediaserver...toplevel` and
  `-base`) niced; commit with trailer line `Homelab-Update: true` and a changelog body (flake input rev changes, image
  changes, flagged list); `git fetch && git rebase origin/master`; push HEAD:master. CI (eval) then GitOps deploy.
- `scripts/update-images.py` (in this branch, untested; first run takes minutes): anonymous registry API, rewrites
  every `"host.tld/repo:tag@sha256:..."` string in modules/**/*.nix (also `:${tagvar}` form for authentik), same-track
  rules (semver same major; 0.x same minor; CalVer same month; `patch-only`/`hold`/`digest-only` via
  `scripts/update-images.rules`), writes flagged cross-major/unfollowable items to `update/flagged.txt`.
  TODO: run it dry (`python3 scripts/update-images.py`), fix bugs (check tag-variable rewriting, comment lines, the
  `if tag in tags or True` leftover), run with --apply on a scratch copy and review the diff.
- GitOps hold (modules/base/gitops.nix, small edits): gate script: first un-reverted commit with trailer
  `Homelab-Update: true` in `$head..$remote`; if outside the window or gaming, deploy only up to its parent. Normal
  commits still deploy at once. Also add `homelab-update-gate list BASE TARGET` to know whether the range contains
  update commits (ignore ones reverted by a commit with trailer `Homelab-Update-Reverted: <hash>`).
- Post-deploy verification and rollback (`homelab-update-verify pre|post`, Python, called from gitops around the
  switch): `pre` runs the scheduled smoke test to a baseline and snapshots failed units/NRestarts/system path; `post`
  waits ~3 min, runs smoke again (re-run after 2 min to drop transients); regression = a check PASS before and FAIL
  now, or a new failed unit, or NRestarts +3. On regression: `nixos-rebuild switch --rollback --no-reexec`, `git
  revert` of the update commit(s) pushed with the deploy key (message with trailer `Homelab-Update-Reverted:`), keep
  /var/lib/homelab-gitops/deployed at the old commit, file an issue (changelog: lock rev changes, image diff,
  `nix store diff-closures`) through the watcher. Add a watcher mode `--file-issue --source auto-update --key K
  --title T --text-file F --no-autofix` reusing file_issue/notify. On success record the last good state in
  /var/lib/homelab-updates/last-good/ (commit, flake.lock, images list, changelog).
- Test the rollback path safely: `--dry-run` with synthetic pre/post JSONL where one check goes PASS->FAIL, and the
  revert/push against a temp bare repo. Do not roll back production to test.
- Smoke checks to add: `update.last-run` (last update run, success or "nothing to update", no older than ~2 days,
  from /var/lib/homelab-updates/last-run), `update.flagged` (WARN listing update/flagged.txt; put it as
  `report-only:` in smoke-ignore.txt), maybe `update.rollback` (rolled back within 3 days).
- Docs: AGENTS.md (Deploy/updates section), docs/testing.md, a docs/updates.md.

### 7. Automatic reboot in the window (NOT DONE; TPM finding)
Owner allows reboots inside the window (e.g. kernel/initrd change) but only if the TPM unlock survives and never while
gaming. Finding on 2026-12-11: root LUKS has one `systemd-tpm2` token (keyslot 1) plus a passphrase slot; the token's
`tpm2-pcrs` is `[7]`, bank sha256, no pubkey; Secure Boot is disabled; PCR 7 (secure-boot policy) does not cover
kernel or initrd, so a kernel/initrd update does not change it. Live unseal was NOT tested (`cryptsetup open
--test-passphrase --token-only --token-type systemd-tpm2` returned non-zero silently; investigate or skip). Plan: in
`homelab-update-verify post`, after a clean verification, if /run/booted-system differs from /run/current-system in
kernel/initrd/kernel-modules, inside the window, not gaming, and `cryptsetup luksDump --dump-json-metadata` shows a
systemd-tpm2 token whose pcrs are a subset of [7]: ntfy "rebooting for kernel update" and `systemctl reboot`.
Otherwise skip the reboot and file an issue/ntfy (the existing `sys.reboot` smoke WARN also shows pending kernels).
Make it an option `homelab.updates.autoReboot` (default true) so it can be switched off.

## Files in this branch
- scripts/update-images.py, scripts/update-images.rules (new, untested)
- HANDOVER-smoke-updates.md (this file)
