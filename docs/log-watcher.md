# Log watcher and automatic diagnosis-and-fix

Everything already logs to journald (native units, and podman containers through the journald log
driver). No Loki or agent: a timer reads only the NEW journal entries every few minutes, files an
issue for what looks really broken, and (optionally) lets headless Claude diagnose and fix it.
Code: `modules/base/log-watcher.nix`, `modules/base/log-watcher/{watcher.py,autofix.py,
autofix-prompt.md,ignore.txt}`.

```
journald --(cursor)--> homelab-log-watcher (timer, 3 min) --> dashboard issue (source log-watcher) + ntfy
                                              |
                                              +--> queue --> homelab-autofix (oneshot, travis) --> claude -p
                                                    worktree -> fix -> push to master -> GitOps deploys
                                                    note/resolve on the issue
```

## Detection
Per run, state in `/var/lib/homelab-log-watcher/state.json` (journal cursor, fingerprints, NRestarts):
- **Failed units**: `systemctl list-units --failed`.
- **Application errors** in the new entries. podman tags EVERY container stderr line as priority `err`,
  so for containers the app's own level decides: JSON `level`/`severity` fields (a JSON line with
  a level field is judged by it alone), `level=error`, `[ERROR]`, a standalone `ERROR`/`FATAL`/`CRITICAL`/
  `PANIC`, `panic:`, `Traceback`, .NET `fail:`/`crit:`, `Unhandled exception`, klog `E1210 ...`. For
  native (non-container) units priority <= err counts too. Lines of PID 1 (`init.scope`) are skipped.
- **Restart loops**: a service whose `NRestarts` grew by 3 or more since the previous run.
- **Fingerprint** = unit + message with numbers, ids, uuids, hashes and timestamps replaced. One issue
  per fingerprint per 12 h. At most 5 new issues per run (the rest become one "N more distinct problems").
- **Built-in exclusions** (code, `watcher.py`): lines of `homelab-log-watcher.service`, `homelab-autofix*.service` and
  the `homelab-complaints` CLI are never findings (they quote the original error: a feedback loop; their unit
  failures still count); log lines from the dev sandbox (`dev.slice`, user `dev`) are never findings (a persistent unit there still counts when it fails or loops); transient units started with `systemd-run` (and names `*-trial*`, `*-test*`, `lw-test*`) are
  somebody's experiment and ignored for log lines, failures and restarts; kernel I/O errors for a disk listed in
  `/run/homelab-spindown/stopped` (written by `homelab-spindown-idle` for the disks it stopped on purpose) are ignored.
- **Ignore list**: `modules/base/log-watcher/ignore.txt` (regexes searched in `<unit>: <message>`, each
  with its reason) plus `homelab.logWatcher.ignore`. Seeded from the real journal of the cutover
  week; normal operation yields no issues. A line `while-frozen:<unit> REGEX` applies only while gaming
  mode has `<unit>` frozen and up to 10 min after the thaw (read from `/run/homelab-gaming/state.json`),
  for errors the freeze causes in other services (immich-server's ML jobs).
- Sample lines are redacted (passwords, tokens, keys, long opaque strings, URL credentials).
- First run only records the journal tail (no backlog flood). Cost of a run: about 0.3 s CPU for
  20k entries (`Nice 15`, idle IO and CPU class, `MemoryMax 128M`, `--after-cursor`, at most 20000 entries).

A new issue is filed with `homelab-complaints add --source log-watcher --app <app> --severity
<annoying|broken> "..."` (failed units and restart loops are `broken`, log errors `annoying`), pushed
to ntfy (the `octo/NTFY_URL` secret through the sops template `log-watcher-ntfy.conf`, passed to curl as
a config file: the URL is never in a command line or log) and queued for auto-fix.

## Jobs that finish but partly failed
A oneshot that exits 0 can still have failed items. Convention: the job's last log line is
`HOMELAB_RESULT failed=N [key=value ...]` (`failed`, `failures`, `errors` are summed). N > 0 files an issue of
kind `result` (one per unit, `broken`) although the unit succeeded; `failed=0` is silent. Fallback without the
convention: a line with `done`/`finished`/`completed`/`summary` and `failed=N`, `errors: N` or `N failures`, N > 0
(a `progress:` line does not count). The journal scan only reads new entries, so a job that finished before the
watcher existed is covered by a smoke check on its result instead (example: `music.errors`). Never hide
failures behind exit 0 without one of these.

## Smoke-test results
`homelab-log-watcher --smoke RESULTS.jsonl [--smoke-confirm RERUN.jsonl]` is how `homelab-smoke-scheduled`
(docs/testing.md) reports. Same routing as journal issues (`file_issue`, `notify`, `enqueue`), source `smoke-test`,
state in the same `state.json` (`smoke`). Acknowledge with `modules/base/log-watcher/smoke-ignore.txt` or
`homelab.logWatcher.smokeIgnore`: `ignore: <check regex>` or `report-only: <check regex>` (no auto-fix). A complaint
closed as `wontfix` is respected while the check keeps failing; one closed as `resolved` while it still fails is
filed again after 24 h. `--dry-run` shows what would be filed.

## Issues from other tools
`homelab-log-watcher --file-issue --source S --key K --title T --text-file F [--no-autofix] [--severity broken]` files one
issue (complaint + ntfy, deduplicated per source/key for the dedupe window) and `--notify TEXT [--title T]` sends only the
push. `homelab-update-verify` uses them (source `auto-update`, no auto-fix: the owner decides about a rolled-back update).

## Auto-fix (`homelab-autofix`)
Started by the watcher when the queue is not empty (never on a schedule). As user `travis`:
1. Guards: one run at a time (flock), `homelab.logWatcher.autofix.maxRunsPerDay` (6) per UTC day, a
   fingerprint is abandoned after 2 failed attempts (a note says so), 20 min timeout per run, a
   budget cap per run, issues from `homelab-autofix` / `homelab-log-watcher` units are never auto-fixed.
2. `git worktree add --detach /var/lib/homelab-autofix/wt-<id> origin/master` of the clone in
   `/etc/nixos/homelab`, so the clone's working tree (which GitOps requires clean) is never touched.
3. `homelab-agent-run` (backend `homelab.agent.backend`, default Claude: `claude -p --permission-mode auto ...`, see `docs/agent.md`)
   with the prompt `autofix-prompt.md`: read `AGENTS.md` first, diagnose (journalctl, systemctl,
   podman), runtime fix with sudo where needed, config fix committed in the worktree with
   `Keylessboi` identity and a `Co-Authored-By: Claude Opus 5.5` line, pushed to `origin master`
   (deploy key), verify, then `homelab-complaints note` and `resolve`. If unsure or risky it only
   writes the diagnosis and leaves the issue open. No force push, no history rewrite, no music
   migration, no secrets, no destructive disk/ZFS work.
4. The transcript summary (assistant text, tool calls, result, cost) is in the journal:
   `journalctl -u homelab-autofix`. If Claude did not close the issue the unit adds a note
   (and counts a failed attempt for the fingerprint). The worktree is removed afterwards; unpushed
   commits stay on a branch `autofix/<id>` in the clone.

The push goes through GitOps (`modules/base/gitops.nix`): CI must pass, then the server deploys it
within minutes. An auto-fix therefore never runs `nixos-rebuild`.

## Options
`homelab.logWatcher.{enable, interval (3min), ignore, dedupeHours, maxEntriesPerRun, restartThreshold,
journal.maxUse (2G), journal.retention (30day), autofix.{enable, maxRunsPerDay, maxFailuresPerIssue,
timeoutMinutes, repo}}; model and budget moved to `homelab.agent.claude.{model,maxBudgetUsd}` (docs/agent.md)`. The journal is persistent with `SystemMaxUse=2G`,
`MaxRetentionSec=30day`, so there is history for the watcher, the dashboard and Claude.

## Operating it
```bash
sudo homelab-log-watcher --dry-run                  # what would be filed right now (changes nothing)
sudo homelab-log-watcher --dry-run --since -24h     # tune the ignore list against a window
sudo systemctl start homelab-log-watcher            # one real run now
journalctl -u homelab-log-watcher -u homelab-autofix --since -1d
ls /var/lib/homelab-autofix/queue                   # issues waiting for auto-fix
sudo homelab-complaints list --open
homelab-autofix --id <issue-id> --unit <unit> --no-push   # diagnose only, by hand (test)
```
Disable the auto-fix: `homelab.logWatcher.autofix.enable = false` (issues are still filed).
A known-harmless message: add a regex with a comment to `ignore.txt`.
