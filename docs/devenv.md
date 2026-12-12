# Dev environment

Purpose: development work (Android/Gradle builds, cross-compiling C++, AI agent sessions) runs
in a sandbox so it can never disturb the homelab: no OOM kills of apps, no CPU/IO starvation, no
dirty GitOps clone, no growth of snapshotted or replicated datasets. Module:
`modules/base/devenv.nix`, options under `homelab.devenv`.

## Layout
- User/group `dev` (uid/gid 1100): no password, no SSH keys, not in wheel, not a Nix trusted user.
  `travis` is in group `dev` and can read its files.
- Dataset `rpool/dev` mounted at `/srv/dev`, created idempotently by `homelab-dev-dataset.service`
  (never destroys or rolls back). Projects live in `/srv/dev/<project>`, the home is `/srv/dev/home`.
- `/srv/dev/CLAUDE.md` is installed read-only (root, 0644) from the Nix store on every start of the
  dataset unit. It holds rules for Claude Code only (lead agent plus two Sonnet subagents, use
  `devrun`, keep big outputs under `/srv/dev`). It is Claude-specific on purpose: `AGENTS.md` stays
  backend-neutral and no `/srv/dev/AGENTS.md` exists. Edit the text in the module.

## Usage
```
devrun                      # interactive bash -l as dev, inside dev.slice
devrun ./gradlew assembleDebug
devrun --status             # dev.slice memory/CPU/IO summary
```
`devrun` uses `sudo systemd-run` (root or wheel only): `--pty` when stdin and stdout are TTYs,
`--pipe` otherwise (agents), and returns the command's exit code. The working directory is `$PWD`
if under `/srv/dev`, else `/srv/dev`. Processes run with OOMScoreAdjust=900, Nice=10 and idle IO
class, so the kernel OOM killer picks them first.

## Limits
`dev.slice`: MemoryMax 7G (no MemoryHigh: throttling stalled the OpenCode server; at the cap the kernel kills the biggest process instead, and `godmode-opencode` has `OOMPolicy=continue`), no swap, CPUWeight 20, IOWeight 20, TasksMax 4096;
dataset quota 200G. Change with `homelab.devenv.{memoryHigh,memoryMax,cpuWeight,ioWeight,quota}`
and rebuild (the quota is re-applied at each start of the dataset unit).

## Rules
- Never do dev work in `/etc/nixos/homelab` (the GitOps clone) or `/root`: any uncommitted change
  in the clone blocks deploys. Use a separate clone or worktree under `/srv/dev`.
- `rpool/dev` is disposable: not snapshotted (sanoid lists datasets explicitly) and not replicated
  (syncoid only covers `rpool/apps` and `rpool/postgres`). Keep anything valuable in git remotes.
- Builds requested from `devrun` via `nix build` run in nix-daemon, outside the slice. Avoid heavy
  ones, or use `--cores 2 --max-jobs 1`.
- Check usage: `devrun --status`, `systemd-cgtop`, `zfs list -o name,used,quota rpool/dev`.

## Services in the dev environment
- God Mode, a coding-agent harness, and its OpenCode server (tailnet only): `docs/godmode.md`.
- REA (reverse-engineering MCP server and skill) for all agents: `docs/rea.md`.

## Root access

The `dev` user (OpenCode, God Mode) has passwordless sudo (`homelab.devenv.passwordlessSudo`, default on, owner decision 2026-12-11), so OpenCode can do server-wide work, not only dev-container work. Its own processes stay in `dev.slice`; commands it runs with sudo are not sandboxed.
