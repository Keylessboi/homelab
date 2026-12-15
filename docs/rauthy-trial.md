# Rauthy trial (loopback-only proof of concept)

Status: written 2026-12-13 on the owner's request, NOT yet deployed or tested (the owner was gaming; only
`nix eval` was run). This is phase 1 of `docs/authentik-replacement.md`. Nothing here touches a public site,
DNS, Postgres, ZFS datasets or sops.

## What runs

Option `homelab.rauthyTrial.enable` (module `modules/apps/rauthy-trial.nix`, default false, set true in
`modules/apps/default.nix`).

| Piece | Where | Notes |
|---|---|---|
| Container `rauthy-trial` | host network, `127.0.0.1:18443` | image `ghcr.io/sebadob/rauthy:0.38.3` pinned by digest (update rule: `patch-only` in `scripts/update-images.rules`), `--memory=256m`, caps dropped |
| Hiqlite (embedded SQLite/Raft, one node) | `127.0.0.1:18446` (raft), `127.0.0.1:18447` (api), data in `/var/lib/homelab-trials/rauthy/data` | no Postgres, no new dataset (lives on the rpool `/var` dataset) |
| Caddy site `http://localhost:18444` | bound to `127.0.0.1` | reverse proxy to Rauthy = the issuer / login origin |
| Caddy site `http://localhost:18445` | bound to `127.0.0.1` | dummy app answering `ok`, behind forward auth (`/` advanced, `/bearer` simple), `/oidc/rauthy/callback` injected |
| `rauthy-trial-secrets.service` | oneshot, root, umask 077 | creates `/var/lib/homelab-trials/rauthy/{container.env,trial.env,bootstrap/*.json}` only if missing, never rotates, never prints |
| `scripts/rauthy-trial-setup.sh` | run by the agent after the deploy | verification only, ends with `HOMELAB_RESULT failed=N` |

Ports 18443 to 18447 are in `LOOPBACK_PORTS` of the smoke test (`net.loopback-only` fails if one is bound to a
wildcard address). All Caddy trial sites use `bind 127.0.0.1`; the `http://` scheme also disables automatic
HTTPS for them. Nothing is opened in the firewall.

Test accounts (created by Rauthy's bootstrap files on the first start with an empty database): the admin
`admin@localhost` (password in `BOOTSTRAP_ADMIN_PASSWORD_PLAIN` of `container.env`, same value as
`TRIAL_ADMIN_PASSWORD` in `trial.env`), the user `trial-user@localhost`, the clients `fwd-auth-test`
(forward auth) and `trial-oidc` (OIDC, password grant for scripted tests). Only root can read the files:
`sudo grep -m1 ^TRIAL_ADMIN_PASSWORD= /var/lib/homelab-trials/rauthy/trial.env`.
Reset the trial: `systemctl stop podman-rauthy-trial; rm -rf /var/lib/homelab-trials/rauthy; systemctl restart rauthy-trial-secrets podman-rauthy-trial`.
Remove it: set `homelab.rauthyTrial.enable = false` and delete the directory.

## Reaching the admin UI from the owner's machine

```
ssh -L 18444:127.0.0.1:18444 -L 18445:127.0.0.1:18445 travis@<server>
```

Then open `http://localhost:18444/auth/v1/admin` (admin UI) and `http://localhost:18445/` (the protected dummy
app: expect a redirect to the Rauthy login, then `ok`). Use the name `localhost`, not `127.0.0.1`: the Caddy
sites, the issuer, the redirect URIs and the WebAuthn origin all say `localhost`. Keep both tunnels on the same
ports (the ports are part of the origins).

Passkeys: WebAuthn needs a secure context and an RP ID that is a domain. Browsers treat `http://localhost` as a
secure context, and `RP_ID = localhost` / `RP_ORIGIN = http://localhost:18444` are set, so registering a passkey
through the tunnel should work. Not verified (nobody has tried it). The RP ID is `localhost` only for this trial;
the production RP ID (decision D2) is a separate, permanent choice. Passkeys from the trial are worthless later.

## Settings and where they come from

Book at the pinned tag: `https://raw.githubusercontent.com/sebadob/rauthy/v0.38.3/book/src/<path>`
(reference config `config/config.md`, minimal config `config/config_minimal.md`).

| Setting (env var) | Value | Source |
|---|---|---|
| `LISTEN_ADDRESS`, `LISTEN_PORT_HTTP`, `LISTEN_SCHEME` | `127.0.0.1`, `18443`, `http` | `config/config.md` `[server]` (listen address "can bind to a specific IP"; scheme `http`) |
| `PUB_URL` | `localhost:18444` (host:port, scheme comes from `LISTEN_SCHEME`; with the proxy the issuer is `http://localhost:18444/auth/v1`) | `config/config.md` `[server]` pub_url, `config/config_minimal.md` |
| `PROXY_MODE`, `TRUSTED_PROXIES` | `true`, `127.0.0.1/32` | `work/forward_auth.md` (Caddy section: without it forward auth fails with "Invalid proxy peer IP") |
| `COOKIE_MODE` | `danger-insecure` | `config/config.md` `[access]` cookie_mode (`host`, `secure`, `danger-insecure`: "never be used unless you are just testing on localhost"). This is the plain-HTTP switch |
| forward auth query `danger_cookie_insecure=true` | in the Caddy `uri` | `work/forward_auth.md`: "makes the cookie insecure for local testing ... via plain HTTP" |
| `RP_ID`, `RP_ORIGIN` | `localhost`, `http://localhost:18444` | `config/config.md` `[webauthn]` (the origin must include the port) |
| `ENC_KEYS`, `ENC_KEY_ACTIVE` | `<id>/<base64 of 32 random bytes>`, `<id>` (id 2 to 20 chars) | `config/encryption.md`, generated as `openssl rand -hex 4` and `openssl rand -base64 32` |
| `HIQLITE`, `HQL_NODE_ID`, `HQL_NODES` | `true`, `1`, `1 127.0.0.1:18446 127.0.0.1:18447` (format `id addr_raft addr_api`) | `config/config.md` `[cluster]` |
| `HQL_LISTEN_ADDR_API`, `HQL_LISTEN_ADDR_RAFT` | `127.0.0.1` (default is `0.0.0.0`, i.e. all interfaces, which matters on the host network) | `config/config.md` `[cluster]` |
| `HQL_SECRET_RAFT`, `HQL_SECRET_API` | random, 40 chars (at least 16, different from each other) | `config/config.md` `[cluster]` |
| `HQL_DATA_DIR`, `BOOTSTRAP_DIR` | `/app/data`, `/app/bootstrap` (mounted from the state directory) | `config/config.md`; `getting_started/docker.md` (data volume `/app/data`, image user 10001) |
| `BOOTSTRAP_ADMIN_EMAIL`, `BOOTSTRAP_ADMIN_PASSWORD_PLAIN` | `admin@localhost`, random | `config/bootstrap.md` "Admin User" (applied on an empty database) |
| bootstrap `api_keys.json`, `users.json`, `clients.json` | one read-only API key, one test user, two confidential clients | `config/bootstrap.md` "API Key" / "Advanced / Custom Configuration", field formats from `src/data/src/migration/bootstrap/types.rs` at v0.38.3 |
| `SMTP_URL`, `RAUTHY_ADMIN_EMAIL`, `EVENT_EMAIL` | `localhost` (nothing listens: no mail is sent), `admin@localhost` | `config/config.md` `[email]`, `[events]`. There is no documented "email off" switch; users come from the bootstrap files so no mail is needed |
| `DISABLE_APP_VERSION_CHECK` | `true` | `config/config.md` (otherwise Rauthy asks the GitHub API for the latest release) |
| `SPONSOR_EMAIL_REMINDER_DISABLE`, `METRICS_ENABLE`, `SWAGGER_UI_ENABLE`, `LDAP_ENABLE` | `true`, `false`, `false`, `false` | `config/config.md` (the last three are the defaults, set explicitly) |
| `HTTP_DANGER_UNENCRYPTED` | NOT set | only for Rauthy's own outgoing HTTP client (federation, backchannel logout over http); not needed here |
| Hiqlite backups | default (`HQL_BACKUP_CRON` 02:30 into the data dir, local copies kept 3 days) | `config/config.md`; `config/backup.md` |

Forward auth: client `fwd-auth-test` has a secret (so Rauthy does not force PKCE), the first redirect URI is the
absolute `http://localhost:18445/oidc/rauthy/callback`, the allowed origin is `http://localhost:18445`, flow
`authorization_code` only. This is the client shape required by `work/forward_auth.md`. The Caddy site is the
"Caddy" example of that page (injected `/oidc/rauthy/callback` with `rewrite .../forward_auth/callback?{query}`,
`forward_auth` with `uri .../forward_auth?redirect_state=302`). Auth headers (`AUTH_HEADERS_ENABLE`) are left
off, so no `copy_headers` yet.

## What the PoC proves and what it does not

`scripts/rauthy-trial-setup.sh` (run after the deploy) checks: health, OIDC discovery and issuer, the bootstrap
clients and user exist (API key), unauthenticated forward auth answers 302 to Rauthy or 401, the injected callback
route reaches Rauthy, a valid Bearer token passes the simple forward auth (`/bearer`) and a tampered one does not,
no trial port is on a non-loopback address.

Needs a human or a browser (not scriptable here): the interactive login through `http://localhost:18445/`
(redirect to Rauthy, login, redirect back through the injected callback, `ok`); passkey registration; TOTP
availability; the `groups` claim and a custom attribute claim (`immich_quota`); header injection
(`AUTH_HEADERS_ENABLE`, groups separator for the dashboard); RS256 per client for Immich; `offline_access` for
Vaultwarden; `preferred_username` equal to the old usernames.

Unverified (written from the docs, never run): the exact container start (image default config, user 10001
writing to the mounted data dir), `SMTP_URL=localhost` being accepted without a reachable relay, the password
policy accepting the generated passwords, `http://` redirect URIs and origins being accepted for a client, an
empty `challenges` default for confidential clients, the password grant on `trial-oidc`, the simple forward auth
accepting that token, `/auth/v1/health` as health path, and the Caddy site syntax (never built). The script
reports each of these as a FAIL with a hint; fix the module, not the check.

## Owner decisions still open (docs/authentik-replacement.md section 4)

The trial does not answer D1 to D7 and none of them is needed to run it:

- D1 new public hostname and DNS for the IdP (the trial uses none),
- D2 passkey RP ID (permanent; the trial uses `localhost`),
- D3 database: Hiqlite on its own dataset (the trial keeps it in `/var/lib`, not replicated) or Postgres,
- D4 which users must be re-enrolled,
- D5 how long Authentik stays read-only after the cutover,
- D6 SMTP relay reuse for activation and recovery mail (the trial sends no mail),
- D7 accept the single-maintainer risk (Rauthy) or choose Kanidm plus oauth2-proxy.

## Result of the first run (2026-12-15)

The trial is deployed and `scripts/rauthy-trial-setup.sh` ends with `failed=0`: the bootstrap files were applied on
the first empty start (API key, two clients, test user), the password grant and the simple forward auth work, and
the advanced forward auth redirects to the login. Notes from the run:

- With `PROXY_MODE=true` Rauthy builds the issuer and all redirects with https
  (`https://localhost:18444/auth/v1/`) even though the loopback proxy speaks plain http. The scripted checks accept
  that; a browser login through the http tunnel therefore cannot complete. The interactive flow and the passkey are
  tested on the production instance (`docs/authentik-replacement.md`, cutover runbook).
- The discovery document is served at `/.well-known/openid-configuration` and at
  `/auth/v1/.well-known/openid-configuration` (same content).
- The verification script needs `jq`; root has none in PATH, the script finds one in the Nix store (D-20261215-60).
- No reset of the trial is needed.
