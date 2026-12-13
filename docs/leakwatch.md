# Memory-leak watch: detect, diagnose to the code, report upstream

`modules/base/leakwatch.nix`, code in `modules/base/leakwatch/{leakwatch.py,diag.py,redact.py,ghpost.py,diag-prompt.md}`,
dashboard card "Upstream drafts" (`modules/apps/dashboard/`). Works for any systemd service and any podman
container; nothing is specific to an app.

```
timer (10 min) -> homelab-leakwatch sample  -> /var/lib/homelab-leakwatch/samples.jsonl (7 days)
               -> homelab-leakwatch detect  -> flags.json; new flag -> queue/ -> homelab-leakdiag (agent, travis)
agent: profile live process, diff snapshots, map to upstream source at the installed version, search upstream issues
     -> sudo homelab-leakwatch draft-save (REDACTION IN CODE) -> drafts/<id>.json
     -> auto-post when every gate holds (+ ntfy), else dashboard card: Post issue / Discard
```

## Sampler
Every 10 min, per `system.slice` service: anon memory (`memory.stat anon`, i.e. heap, excluding page cache and
shmem, so ZFS ARC, file cache, database buffer pools and tmpfs never count), `memory.current`, and the systemd
`InvocationID` (changes on every start). For podman containers the service cgroup only holds conmon (~1 MB), so the
sampler finds the container's own `libpod-<id>.scope` through conmon's `-c <id>` argument and samples that.

## Detector (rule, with the reasoning behind each default)
A unit is flagged only when ALL hold, over the current run (since its last start; a restart resets the trend and a
unit that restarts more often than daily is never flagged, its leak is already contained):
- run is at least 24 h old (`minHours`) and at least 75% of the hourly bins have samples (no gaps);
- robust (Theil-Sen) growth of the hourly medians, extrapolated over the run, is at least **200 MiB** (`minGrowthMiB`,
  below that nothing matters) and at least **25%** of the start level (`minGrowthPercent`, small drifts of big processes);
- monotone: Mann-Kendall tau >= **0.8** (`minMonotone`) and linear: R-squared >= **0.85** (`minLinearity`). Rules out
  daily cycles, noise, and a cache that fills and then saturates;
- no single hour-to-hour jump is more than **25%** of the whole rise (`maxStepShare`): a one-off model load, warm-up
  or staircase of loads is a step, not a leak;
- the current level is still near the fitted line (growth has not receded).
Also flagged: an OOM kill of a unit (journal: "killed by the OOM killer" / `Failed with result 'oom-kill'`, which
includes `MemoryMax` hits), once per event. Defaults come from general reasoning, not from any app; there is no per-app
entry anywhere. `ignoreUnits` is only the host's own jobs (`homelab-*`) and transient experiments. A flag clears after
48 h without a finding. Caches kept in process memory that grow and then plateau can still be flagged once during the
fill; the diagnosis then says `not-leak` and nothing is reported.
Synthetic check of the rule (steady, noisy, slow, flat, daily cycle, staircase, one big load, saturating cache,
restarts, young run): only the steady and the noisy-steady series flag.

### Oversize (high, not growing)
A unit whose anon memory stays above **512 MiB** (`big_mib`) for the last **6 h** of its current run (10th percentile of
the samples, so short dips clear it) is flagged `oversize` even if it does not grow. The growth rule alone missed octo on
2026-12-11: it held 1.2-1.4 GB for hours, then shrank, so it was never a "leak". An oversize flag queues the same
diagnosis (find what holds the memory and the setting that bounds it). It never auto-posts upstream (auto-post needs a
growth flag). `big_ignore` (regex in `LEAK_CFG`, built from `homelab.leakwatch.bigUnits`, which each module sets for its own unit with a reason) exempts units that are big by design. Transient units (started with
`systemd-run`, any `--unit` name, e.g. a VM sized by its `-m`) are never flagged `oversize`; growth and OOM still apply.

## Diagnosis (`homelab-leakdiag`, the agent of `homelab.agent.backend`)
At most one per unit per 7 days and 2 per day; skipped (queue kept) while the owner is gaming. Prompt:
`diag-prompt.md`. The agent: gathers evidence and the installed version, profiles the live process with the tool that
fits the runtime (Go pprof, .NET gcdump/counters if available, Node heap snapshots, Python tracemalloc/memray, JVM jcmd,
native heaptrack or jemalloc profiling), diffs two snapshots far apart, shallow-clones the upstream source at the exact
installed version read-only, cites file:line and why it leaks, proposes a minimal patch, searches upstream issues
(read-only), decides leak / not-leak / fixed-upstream / already-reported with a confidence, and saves the result with
`sudo homelab-leakwatch draft-save`. The tools come from Nix (`homelab.leakwatch.diag.tools`; the .NET tools are not
packaged in nixpkgs). A profile that needs a restart or flag goes through the normal git flow as an opt-in temporary option,
one app at a time, and runs only in the maintenance window (`homelab.maintenance.window`, 01:00-05:00) and not while
gaming; outside the window it only does diagnosis that needs no restart. The agent has no GitHub token and never posts.

## Redaction (code, not prompt)
`redact.py` runs in `draft-save`, again in the dashboard preview and again right before posting: secrets and tokens, URL
credentials, emails, MACs, IPv4/IPv6, hostnames and the domain (`*.sandstorm.chat`, `*.ts.net`, host name), usernames,
paths under `/srv /tank /oldtank /home /root /mnt /etc/nixos`, media/document file names, UUIDs, long opaque strings,
nix store hashes, plus `homelab.leakwatch.redact.extraTerms`. Idempotent. The reasons are stored on the draft and shown.

## Posting
`ghpost.py` is the only code that uses the token. The token comes from sops: `github/UPSTREAM_ISSUE_TOKEN`
(`secrets/README.md`) and `homelab.leakwatch.tokenSecret = true`. Without it everything still works but nothing can be
posted: the card offers the text to copy and the upstream "new issue" link, and ntfy says a draft is ready.
- **Automatic** (`autoPost.enable`, default on): leakwatch posts by itself only when ALL hold: the trend rule flagged the
  unit (not a drill), verdict `leak` with confidence `high`, the code location has `file:line`, redaction changed
  nothing, the duplicate search found nothing (a "+1 with data" comment when an upstream issue exists), the target is not this
  homelab's own repo, and the unit has not been reported within 30 days (`autoPost.daysPerApp`). The post is listed on the card
  (with the link) and pushed to ntfy. Anything below the bar stays a draft.
- **Dashboard**: admin-only (forward-auth headers), `Post issue` / `Discard`, POST with the same Origin/Content-Type CSRF
  checks as the complaint form, confirm dialog, the exact redacted text shown. Decisions are logged in the dashboard state.
- The agent states its own confidence; the gates cannot verify it. Review the posted list now and then.

## Operating it
```bash
sudo homelab-leakwatch status             # samples, flags, drafts
sudo homelab-leakwatch detect --no-queue  # run the detector now, no diagnosis
journalctl -u homelab-leakwatch -u homelab-leakdiag --since -1d
ls /var/lib/homelab-leakwatch/{queue,drafts}
```
Tests without touching GitHub: `LEAK_STATE=/tmp/x homelab-leakwatch flag --unit demo.service --synthetic` plants a drill flag
(never auto-posted); `homelab-leakwatch draft-save` only writes files. `LEAK_*` env vars override paths.
