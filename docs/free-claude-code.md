# Free Claude Code proxy

[Free Claude Code](https://github.com/Alishahryar1/free-claude-code) (FCC, AGPL-3.0) serves the Anthropic API from
other model providers. Module: `modules/apps/free-claude-code.nix`; the source rev is pinned in `flake.nix`
(`fcc-src`), bump it by hand after reading the upstream changes.

## Setup (owner)
1. Open `https://claude-proxy.sandstorm.chat/` and log in through Authentik (group "authentik Admins").
2. Providers: add an API key, or for ChatGPT / GitHub Copilot click **Connect** and type the shown code at the shown
   address (device sign-in; for ChatGPT, device code authorization must be enabled in its security settings).
   Then Model Config: pick `MODEL` (and optionally per tier), then **Apply**.
3. Within a minute, if the provider answers, `claude` on the server switches to the proxy by itself.
   By hand: `sudo homelab-claude-proxy on|off|status`. `off` stays off until `on`.
   One command direct to Anthropic: `HOMELAB_CLAUDE_DIRECT=1 claude`.

## What is rerouted
- `claude` in shells (including `dev`) and the unattended agent jobs (`homelab-agent-run`: log-watcher auto-fix,
  leak diagnosis, scheduled agent jobs). Those jobs have sudo and push access, and the provider sees what they read.
- NOT Claude Code Remote Control (claude.ai/code, mobile app): it only works with the claude.ai login.
- With the proxy on, claude.ai connectors are unavailable in those sessions.

## Other machines (tailnet only)
`tailscale serve` offers the API (never the admin UI) on port 8083 of this server's tailnet address. The token is
in `/var/lib/fcc-client/token` (group `fcc-clients`). On the other machine, in the shell that starts Claude Code:

    export ANTHROPIC_BASE_URL=http://<server tailnet address>:8083
    export ANTHROPIC_AUTH_TOKEN=<token>
    export CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1 CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1

## Layout and protection
- State (provider keys, token, logs, database): dataset `rpool/apps/free-claude-code`, snapshotted and replicated
  like every app. The keys are not in sops; the admin UI owns them.
- `127.0.0.1:8082` app: upstream trusts loopback callers with the admin UI, so nftables `fcc-admin-guard` admits only
  root, caddy and the service user. `127.0.0.1:8083`: Caddy, API paths only.
- Caddy rewrites Host/Origin for upstream's local-only check, so it refuses foreign origins first.
- Authentik objects live in its database: `podman exec -i authentik-server ak shell < scripts/authentik-claude-proxy.py`.
  When Authentik is replaced by Rauthy, this host needs the same treatment as the other forward-auth hosts.
- Smoke test: `scripts/smoke-test.sh --only fcc`.
