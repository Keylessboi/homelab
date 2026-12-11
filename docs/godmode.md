# God Mode and its OpenCode server

[God Mode](https://github.com/Keylessboi/snifffle) is a budget-aware coding-agent harness: an OpenCode
plugin plus a `gm` command line. It runs here in the dev environment (`docs/devenv.md`): user `dev`,
`dev.slice` limits, files under `/srv/dev`. Module: `modules/apps/godmode.nix`, options under
`homelab.godmode`.

## What runs
| Unit | What it does |
| --- | --- |
| `godmode-setup` | Installs the pinned OpenCode release (`opencodeVersion`) into `/srv/dev/home/.local`, clones the harness to `/srv/dev/godmode` or fast-forwards a clean clone, links the plugin into dev's OpenCode config. Re-runs whenever the server starts. |
| `godmode-opencode` | The OpenCode background server, `127.0.0.1:49374` only. Frozen during game streams (`homelab.gaming.pauseServices`). |
| `tailscaled-godmode` | A second, userspace `tailscaled` with its own node, `godmode-dev`. The main node is untouched; no TUN device, no firewall port. |
| `godmode-serve` (timer) | Every 5 minutes: once that node is logged in, Tailscale Serve sends `https://godmode-dev.<tailnet>.ts.net` and TCP port 49374 to the server. Tailnet only. |

The harness's sandbox needs bubblewrap and pasta; both are on the units' PATH. OpenCode comes from
npm as a prebuilt binary, so `programs.nix-ld` is on.

## One-time steps (the owner)
1. Name: the node name `godmode-dev` must be free. Rename or remove any other node holding it, then log the new node in and open the printed link:
   `sudo tailscale --socket=/run/tailscale-godmode/tailscaled.sock up --hostname=godmode-dev`
2. Model sign-in, as dev: `devrun /srv/dev/home/.local/bin/opencode auth login` (credentials stay in
   `/srv/dev/home`, never in this repo).
3. OpenCode remote access, if wanted: `devrun /srv/dev/home/.local/bin/opencode` and accept remote access
   when OpenCode offers it; clients then connect to this server's route.
4. Check: `devrun node /srv/dev/godmode/src/cli.ts doctor` (every line `ok`).

## Use
- Clients on the tailnet: `opencode --server https://godmode-dev.<tailnet>.ts.net` (the server password
  is in `/srv/dev/home/.config/opencode/service.json`, readable by dev only).
- Harness commands run as dev: `devrun node /srv/dev/godmode/src/cli.ts <command>`; projects live under
  `/srv/dev/<project>`.
- Upgrade OpenCode: change `homelab.godmode.opencodeVersion`, push; the next deploy reinstalls it.
- Logs: `journalctl -u godmode-setup -u godmode-opencode -u godmode-serve -u tailscaled-godmode`.

## Turning it off
`homelab.godmode.enable = false`. `/srv/dev/godmode` and dev's OpenCode files stay (rpool/dev is disposable);
the `godmode-dev` node stays in the tailnet until removed in the admin console.
