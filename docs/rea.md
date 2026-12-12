# REA (Reverse Engineer Anything)

[REA](https://github.com/morluto/rea) (npm `rea-agents`, MIT) is an MCP server plus a skill
(`reverse-engineer-anything`) that lets an agent drive reverse-engineering tools. It is installed for every
agent on the server (Claude Code, OpenCode and the God Mode server in the dev environment, `docs/godmode.md`).
Module: `modules/base/rea.nix`, options under `homelab.rea`.

Scope: your own binaries, debugging, interop, firmware, malware triage, security research. It is NOT for
cracking games, DRM removal or unpacking pirated repacks; the rule in `AGENTS.md` applies to REA as well.

## What runs
| Unit | What it does |
| --- | --- |
| `rea-install` (oneshot) | npm-installs the pinned release (`homelab.rea.version`, 7.1.0) into `/var/lib/rea/<version>`, points the symlink `/var/lib/rea/current` at it, deletes old versions. |
| `rea-register` (oneshot, after `rea-install`) | For each user in `homelab.rea.users`: registers the MCP server `rea` (`/run/current-system/sw/bin/rea mcp`) in Claude Code (user scope, `claude mcp add --scope user`) and in OpenCode (`~/.config/opencode/opencode.json`, `mcp.rea`), and symlinks the `reverse-engineer-anything` skill into `~/.claude/skills/`, `~/.agents/skills/` (shared dir other harnesses read) and `~/.config/opencode/skills/`. Ends with `HOMELAB_RESULT failed=N users=M`. |

`godmode-opencode` has `restartIfChanged = false`, so dev's OpenCode server (God Mode) picks the registration up on
its next restart, not at deploy time.

The `rea` command is on PATH (`/run/current-system/sw/bin/rea`). It is a wrapper that sets `GHIDRA_INSTALL_DIR`
(nixpkgs Ghidra 12.2), `JAVA_HOME` (JDK 25), `GHIDRA_MAXMEM` (default `homelab.rea.ghidraMaxMem`, 2G) and puts
rizin, gdb, apktool and procps on PATH.

Options: `homelab.rea` { `enable` (default true), `version` ("7.1.0"), `users` (default travis, root and the dev
user), `ghidraMaxMem` ("2G") }.

## Use
- Agents: call the `rea` MCP tools or load the `reverse-engineer-anything` skill; nothing to do by hand.
- CLI: `rea doctor --json` (provider status), `rea mcp` (the server on stdio).
- Targets live under `/srv/dev/<project>`; big analyses run as dev via `devrun` (`docs/devenv.md`).
- Downloaded samples are untrusted: own directory, no execution on the host, no interpreters started from inside it.
- Checks: `rea doctor --json`, `claude mcp get rea`, `journalctl -u rea-install -u rea-register`, smoke test group
  `rea` (`rea.install`, `rea.register`, `rea.ghidra`).

## Providers
The wrapper points REA at every free provider it knows (the `REA_*` variables in `modules/base/rea.nix`; a value
already set in the environment wins). `rea doctor --json` shows what it found.
- Analysis engines: Ghidra 12.2 headless (JDK 25, `GHIDRA_MAXMEM` 2G), Kuna, JADX via jadx-headless-mcp 0.8.0
  (pinned jar, the hash REA's docs name), Rizin; radare2 and jadx on PATH as well.
- Native and debugging: GDB, binutils objdump, `file`, UPX, Frida (frida-tools on PATH; REA's npm binding).
- Firmware and artifacts: unblob, binwalk, yara, sigrok-cli (signal recordings).
- Android: apktool, adb (android-tools).
- .NET: ilspycmd. JavaScript: Wakaru 1.14.0 (prebuilt, runs through nix-ld), static JS/Electron analysis.
- Network and web: tshark/capinfos, mitmdump, Chromium for browser captures.
- Desktop capture: Xvfb, xprop, dconf. Resource limits: util-linux prlimit.
- Python 3 with lief, capstone, pefile and pyelftools for ad-hoc scripts.

Not set up (commercial, owner decision): IDA, JEB, Hopper (REA's Hopper installer does not support NixOS).
Not packaged: pwndbg. Docker-backed features (sandboxed build computers, environments) run on podman:
rootless for travis and dev, the system podman for root (owner-approved 2026-12-12).

## Upgrade
Change `homelab.rea.version`, push, deploy. `rea-install` installs the new release, moves `current` and removes
the old version. Re-check with `rea doctor --json` and the smoke test.

## Turning it off
`homelab.rea.enable = false`. Per-user registrations (Claude Code and OpenCode config, skill symlinks) and
`/var/lib/rea` stay until removed by hand.

## Limits and rules
- Ghidra analyses are heavy work: not while the owner is gaming (`homelab-gaming-mode status`), big jobs in the
  maintenance window or under `devrun` (`AGENTS.md`).
- No cracking, DRM removal or pirated repacks, with REA or any other tool.
- TODO: God Mode's bubblewrap sandbox may not expose `/var/lib/rea`; if REA tools fail inside it that is a known
  gap.
