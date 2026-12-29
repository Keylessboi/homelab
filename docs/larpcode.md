# LarpCode

[LarpCode](https://github.com/Tazmyan/LarpCode) is a third-party fork of OpenCode. It replaces stock OpenCode and
the God Mode (snifffle) harness in the dev environment (`docs/devenv.md`): user `dev`, `dev.slice` limits, files
under `/srv/dev`. Module: `modules/apps/larpcode.nix`, options under `homelab.larpcode`.

## What runs
| Unit | What it does |
| --- | --- |
| `larpcode-setup` | Links the pinned release as `larpcode`, `opencode` and `opencode2` in `/srv/dev/home/.local/bin` and adds the homelab policy to the config's `instructions`. |
| `larpcode-local-config` | Installs the server-local content guidelines as `~/.config/opencode/AGENTS.md` and turns Auto JB off. |
| `larpcode` | The background server, `127.0.0.1:49374`. Keeps running during game streams at the lowest CPU/IO weight. |
| `tailscaled-larpcode`, `larpcode-serve` | Only with `homelab.larpcode.tailnet = true` (off). |

LarpCode keeps OpenCode's paths (`~/.config/opencode`, `~/.local/share/opencode`), so sign-ins and sessions carry over.
T3 Code (`docs/t3code.md`) starts it as `opencode`, a small wrapper: T3 requires OpenCode 2.0.18 or newer and
LarpCode numbers its own releases (1.1.1), so `opencode --version` answers with the upstream base (2.3.0).
`larpcode --version` still shows the real release.

## One-time steps (the owner)
- Model sign-in, if needed: `devrun /srv/dev/home/.local/bin/larpcode auth login`.
- Remote access: `devrun /srv/dev/home/.local/bin/larpcode pair --remote`. This exposes the server to the internet
  through the relay (owner-approved 2026-12-11 for OpenCode). Pair again after the switch from OpenCode.

## Settings the owner changes in the app
Network route (`direct`, WARP, Tor) lives in `~/.local/share/opencode/larpcode-settings.json`; the module does not
touch it. Auto JB (`larpcode-abliterated.json`) is kept off by `larpcode-local-config`: when on, LarpCode sends its
bundled profile instead of the workspace `AGENTS.md`. The same unit installs the content guidelines from
`~/.local/share/opencode/larpcode-content-guidelines.md` (server-local; `hosts/awesomemediaserver/larpcode-guidelines.md`
is only a tracked symlink to it, so the text stays off GitHub and CI leaves `AGENTS.md` alone). When the file is
missing, the unit logs that and keeps the current `AGENTS.md`.
LarpCode downloads its tunnel helper and prompt profiles itself, outside the Nix pin.

Two user plugins are installed by `larpcode-setup` from `modules/apps/larpcode-plugins/` into
`~/.config/opencode/plugins` (with their helpers in `plugin-lib`), copied on every start:
`larpcode-warp-guard` re-runs WARP setup after the watchdog tears the tunnel down (backoff, never changes the
mode), and `larpcode-kilo-fallback` moves a session to Kilo Free (`larpcode/free`) when the free pool refuses for
its limit. Both are fixes for D-20261229-4.

## Updates and logs
The nightly updater bumps the version and hash from the release manifest (`docs/updates.md`).
Logs: `journalctl -u larpcode-setup -u larpcode-local-config -u larpcode`.

## Turning it off
`homelab.larpcode.enable = false`; dev's files stay. The removed harness, with its unpushed commits and uncommitted
work, is archived in `/srv/dev/godmode-archive-2026-12-28.tar.gz`.

## GitHub (`gh`)
The dev user is logged in to GitHub with the owner's account (`gh auth login --web`, 2026-12-12; token in
`/srv/dev/home/.config/gh/hosts.yml`, never in this repo). Agents here, and the remote-access relay path, can use it:
revoke it at GitHub, Settings, Applications if in doubt. Re-login: `devrun gh auth login --web`.
