# God Mode and its OpenCode server

[God Mode](https://github.com/Keylessboi/snifffle) is a budget-aware coding-agent harness: an OpenCode
plugin plus a `gm` command line. It runs here in the dev environment (`docs/devenv.md`): user `dev`,
`dev.slice` limits, files under `/srv/dev`. Module: `modules/apps/godmode.nix`, options under
`homelab.godmode`.

## What runs
| Unit | What it does |
| --- | --- |
| `godmode-setup` | Installs the pinned OpenCode release (`opencodeVersion`) into `/srv/dev/home/.local`, clones the harness to `/srv/dev/godmode` or fast-forwards a clean clone, links the plugin into dev's OpenCode config. Re-runs whenever the server starts. |
| `godmode-opencode` | The OpenCode background server, `127.0.0.1:49374` only. Keeps running during game streams at the lowest CPU/IO weight (`homelab.gaming.deprioritizeServices`). |
| `tailscaled-godmode`, `godmode-serve` | Only with `homelab.godmode.tailnet = true` (off): a second, userspace `tailscaled` node, `godmode-dev`, serving the OpenCode server on the tailnet. The server's own Tailscale node (SSH) is separate and always on. |

The harness's sandbox needs bubblewrap and pasta; both are on the units' PATH. OpenCode comes from
npm as a prebuilt binary, so `programs.nix-ld` is on.

## One-time steps (the owner)
1. Model sign-in, as dev: `devrun /srv/dev/home/.local/bin/opencode auth login` (credentials stay in
   `/srv/dev/home`, never in this repo).
2. Remote access: `devrun /srv/dev/home/.local/bin/opencode pair --remote`, accept, and open the one-time
   link in the OpenCode app or a browser. This exposes the server to the internet through OpenCode's
   relay (owner-approved 2026-12-11); paired clients and the server password protect it. The setting
   lives in dev's `~/.config/opencode/service.json`, which `godmode-setup` only changes for hostname and port.
3. Check: `devrun node /srv/dev/godmode/src/cli.ts doctor` (every line `ok`).

## Use
- Clients: paired OpenCode apps and browsers, through OpenCode's remote access. Pair another one with
  `devrun /srv/dev/home/.local/bin/opencode pair --remote`.
- Harness commands run as dev: `devrun node /srv/dev/godmode/src/cli.ts <command>`; projects live under
  `/srv/dev/<project>`.
- Upgrade OpenCode: change `homelab.godmode.opencodeVersion`, push; the next deploy reinstalls it.
- Logs: `journalctl -u godmode-setup -u godmode-opencode`.

## Turning it off
`homelab.godmode.enable = false`. `/srv/dev/godmode` and dev's OpenCode files stay (rpool/dev is disposable);
remote access stays configured in dev's OpenCode files.

## GitHub (`gh`)
`gh` is installed system-wide and on the God Mode units' PATH. The dev user is logged in with the owner's account
(`gh auth login --web`, 2026-12-12, default scopes repo, read:org, gist; token in `/srv/dev/home/.config/gh/hosts.yml`,
0600, never in this repo). `gh auth setup-git` makes git use it for HTTPS pushes. OpenCode is reachable through its relay,
so this token is exposed to that path: revoke it at GitHub, Settings, Applications if in doubt, or replace it with a
fine-grained token limited to the repos the agents need. Re-login: `devrun gh auth login --web`.
