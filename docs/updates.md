# Automatic updates

The server updates itself every night: `flake.lock` (NixOS, nixpkgs and the other flake inputs) and the container
images pinned in `modules/**/*.nix`. Everything is built, tested and deployed by the machinery that already exists
(CI, GitOps, the smoke test); an update that makes the server worse is rolled back by itself and reported.
Code: `modules/base/updates.nix` (+ `modules/base/updates/`), `scripts/update-images.py`, hooks in
`modules/base/gitops.nix`, checks in `scripts/smoke-test.sh`.

## Flow
1. `homelab-updates.timer` ticks every 30 min. `homelab-update-run` (user `travis`, deploy key) acts only inside
   `homelab.maintenance.window` (01:00-05:00, with at least 60 min left), once per 20 h, never while the owner is
   gaming (`homelab-gaming-mode status` active or a `WolfSteam_*` container; the plain `wolf` container does not count).
   It skips while an earlier update commit is still undeployed or an update was rolled back less than 3 days ago.
2. Fresh clone of `origin/master`, `nix flake update`, `scripts/update-images.py --apply`. Nothing changed: done
   (`/var/lib/homelab-updates/last-run` says "nothing to update").
3. Both configurations (`awesomemediaserver`, `-base`) are built (niced). Commit with a changelog (input revs, image
   tags) and the trailer `Homelab-Update: true`, `git rebase origin/master`, push to master.
4. CI (`check.yml`) runs on the push, as for any commit; GitOps will not deploy a commit whose CI failed.
5. GitOps gate (`homelab-update-gate`): an update commit is deployed only inside the window and not while gaming;
   outside it GitOps deploys everything up to the commit before it (normal commits still go out at once).
   Commits with the trailer `Homelab-Update-Reverted: <hash>` cancel an update commit.
6. A deploy that contains an update commit is wrapped by `homelab-update-verify`: `pre` runs the light smoke test and
   records failed units and restart counters; after the switch `post` waits 3 min, runs the smoke test again (a FAIL is
   re-run after 2 min to drop transients) and compares.
   Regression = a check that was PASS is now FAIL, a unit that was not failed is failed, or a service restarted 3+ times.
7. Regression: `nixos-rebuild switch --rollback --no-reexec`, `git revert` of the update commit(s) (pushed with the
   deploy key, trailer `Homelab-Update-Reverted:`), the previous commit stays the deployed one, an issue (source
   `auto-update`, no auto-fix agent, ntfy push) with regressions, changelog and `nix store diff-closures` in
   `/var/lib/homelab-updates/rollback-<hash>.txt`. The rolled-back commit is listed in `rolled-back` and held by the gate
   even if the git revert failed (conflict with later commits: the issue says "revert by hand"). No new update for 3 days.
   Clean: the state is recorded in `/var/lib/homelab-updates/last-good/` (commit, flake.lock, images, changelog).
   A failed build/switch of an update commit goes through the same revert + issue path (GitOps already rolls back).

## Which image updates are applied
`scripts/update-images.py` (anonymous registry API, no skopeo; run it dry first: `python3 scripts/update-images.py`)
rewrites every `"host/repo:tag@sha256:digest"` string (also the `:${tag}` form, which changes the variable) and adds the
digest to tag-only pins. It never crosses a major version: semver stays in the same major, `0.x` in the same minor,
calendar versions (`2026.8.7`) in the same month, floating tags (`stable`) get a new digest, pre-releases are never
chosen. What it will not do is written to `update/flagged.txt` (smoke check `update.flagged`, a WARN for the owner).
A registry error on one image is reported and the others continue. Per-image overrides with reasons:
`scripts/update-images.rules` (`hold` = never touched: digest-only pins, the Wolf/Steam gaming set, Lidarr testing build,
the owner's own image; `patch-only` = databases/object store/Python/Authentik; `digest-only`).
Check what a run would do: `python3 scripts/update-images.py` (dry), or on a copy `--apply --root DIR`.

## Pinned releases
LarpCode (`larpcode.nix`), T3 Code and the Antigravity CLI (`t3code.nix`) are not container images and not in
`flake.lock`. `PINS` in `scripts/update-images.py` updates their version and hash on the same track rules.

## Reboots (kernel/initrd changed)
After a clean verification, and also at every later tick while a kernel waits, `homelab-update-verify reboot` reboots
when ALL hold: `homelab.updates.autoReboot` (default true); the last update verified clean; inside the window; not
gaming; no scrub/resilver, backup, music import/convert or recent writes to the scratch dataset; no reboot in the last
20 h; and the TPM2 gate passes. Otherwise nothing happens (the reason is logged) and, if the TPM gate failed, the owner
gets an ntfy push (once per kernel). The smoke check `sys.reboot` shows a pending kernel.

### TPM2 gate (finding of 2026-12-11)
Root LUKS (`nvme0n1p3`, `/dev/disk/by-partlabel/disk-nvme-luks`) has one `systemd-tpm2` token in keyslot 1 plus the
passphrase slot; the token is bound to PCR 7 only (bank sha256, no signed policy). Secure Boot is disabled, so PCR 7 is
the firmware's secure-boot-policy measurement; kernel and initrd are measured into PCR 9/4, not 7, so a kernel/initrd
update does not change what the token needs. The unseal CAN be tested non-destructively:
```
sudo env LD_LIBRARY_PATH=<systemd>/lib/cryptsetup cryptsetup open --test-passphrase --token-only \
     --token-type systemd-tpm2 /dev/disk/by-partlabel/disk-nvme-luks      # "Key slot 1 unlocked."
```
(`cryptsetup` does not find the systemd token plug-in on NixOS by itself: the earlier silent failure was only the
missing `libcryptsetup-token-systemd-tpm2.so`; `--external-tokens-path` is ignored, `LD_LIBRARY_PATH` works.) It unseals
against the TPM's current PCRs, opens no mapping and touches no keyslot or token. `homelab-update-verify tpm` runs it
together with the "token PCRs are a subset of {7}" check; both must pass. Limits: it proves the unseal for the
current PCR 7; a firmware setting change or enabling Secure Boot would change PCR 7 (the check would then fail before
the reboot, not after). The passphrase slot is kept for manual unlock.

## Commands and files
```
homelab-update-run --dry-run --no-build --force   # show what the next run would commit (nothing is pushed or recorded)
homelab-update-gate list|target|held BASE TARGET  # what GitOps holds (run in /etc/nixos/homelab)
homelab-update-verify tpm                          # the TPM2 unlock gate
homelab-update-verify reboot --dry-run             # would it reboot now?
homelab-update-verify post --dry-run --from A --to B --pre-results P.jsonl --post-results Q.jsonl \
     --pre-snapshot P.json --post-snapshot Q.json  # decision on synthetic data
journalctl -u homelab-updates -u homelab-gitops
```
State in `/var/lib/homelab-updates/`: `last-run` (epoch + outcome), `last-ok`, `last-result`, `rolled-back`,
`rollback-*.txt`, `last-good/`, `clone/` (the job's checkout). Smoke checks: `update.last-run` (a run in the last 2
days; a failed run is a WARN), `update.flagged`, `update.rollback`; all three are `report-only` (owner decides) in
`modules/base/log-watcher/smoke-ignore.txt`.

## Switching it off, owner decisions
`homelab.updates.enable = false` stops the job (the gate and verifier stay: they are GitOps hooks);
`homelab.updates.autoReboot = false` keeps the updates but never reboots. Flagged majors (database majors, a new Authentik
or Octo month, ...) are applied by hand: change the tag in the module, read the release notes, push.
