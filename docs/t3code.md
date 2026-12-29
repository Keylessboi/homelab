# T3 Code (web GUI for coding agents)

[T3 Code](https://github.com/pingdotgg/t3code) drives Claude Code, OpenCode and Antigravity on the server from a
browser. Module: `modules/apps/t3code.nix`, options under `homelab.t3code`.

## What runs
| Unit | What it does |
| --- | --- |
| `t3code` | `t3 serve` as user `dev` in `dev.slice`, `127.0.0.1:3773` only, data in `/srv/dev/home/.t3`. First start switches the OpenCode and Antigravity providers on. |
| `t3code-tailnet` | `tailscale serve`: `https://<node>.<tailnet>.ts.net:8773`, tailnet only. No firewall port, no public hostname, no T3 Connect relay. |

## Connect a device (the owner)
1. The device must be on the tailnet with its own browser able to use it. On a Chromebook, Tailscale inside the Linux
   container only covers Linux apps; the Chrome browser needs the Tailscale Android app.
2. On the server: `homelab-t3-pair`, then open the printed "Pair URL" once (it is a password; short-lived).
3. Sessions: `homelab-t3 auth session list`, `homelab-t3 auth session revoke <id>`.

## Providers (sign-ins are the owner's)
- OpenCode: runs LarpCode (`opencode` on the service PATH links to it, `docs/larpcode.md`) with the dev user's existing sign-in.
- Claude Code: Settings, Providers, Claude, sign in (or `devrun claude auth login`).
- Antigravity: the CLI (`agy`, pinned like T3 Code) is already on the service PATH; Settings, Providers, Antigravity, sign in with Google. Agent swarms use quota fast.

## Limits
Agents share the `dev.slice` memory cap with LarpCode (`docs/devenv.md`). They cannot use `sudo`
(`NoNewPrivileges`); `homelab.t3code.allowSudo = true` changes that. Work under `/srv/dev/<project>`.

## Updating
The nightly updater (`docs/updates.md`) bumps the T3 Code, `agy` and LarpCode pins with their hashes; a new major
(or a new minor while 0.x) is only listed in `update/flagged.txt`. A deploy that changes `t3code` restarts it, which
ends running agent turns; automatic updates deploy inside the maintenance window.

## Troubleshooting a browser that cannot connect
- "Transport error" or "server not found" for the `.ts.net` name while Tailscale is connected: Chrome's **Use secure DNS**
  (Settings, Privacy and security, Security) bypasses Tailscale's name lookup. Turn it off (seen on ChromeOS, 2026-12-28).
- Use the `.ts.net` name, never the Tailscale IP: the certificate only covers the name.
