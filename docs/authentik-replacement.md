# Replacing Authentik with a lighter identity provider (research and plan)

Status: PLAN (2026-12-12); decisions D1 to D7 answered 2026-12-15 (replace Authentik with Rauthy); module `modules/apps/rauthy.nix` prepared and disabled, runbook in section 8. No app has been switched yet. Sections 1 to 7 are the original plan.
Owner decision 2026-12-12: Authentik (server + worker containers, about 1 GB RAM plus swap) is to be replaced by a lighter,
preferably Rust, identity provider. Candidates: Rauthy and Kanidm; Pocket-ID (Go) only as a comparison.

## 1. Inventory: everything that depends on Authentik

Authentik is `modules/apps/authentik.nix` (containers `authentik-server` + `authentik-worker`, image 2026.8.7,
database `authentik` in the shared native PostgreSQL, state `/srv/apps/authentik/{media,templates,certs}`,
public name `authentik.<domain>`). The server container also hosts the embedded outpost on `127.0.0.1:9000`.

| Consumer | Hostname | Protocol / mechanism | Authentik objects | Claims / headers relied on | Secret (sops key names) | App-side settings that must change |
|---|---|---|---|---|---|---|
| Immich | immich | OIDC client `immich-oidc`, issuer `.../application/o/immich/`, signing RS256, mobile redirect `https://immich.<domain>/api/oauth/mobile-redirect` | OAuth2 provider + application `immich` | `preferred_username` (storage label), custom `immich_quota`, `immich_role` (admin mapping), email; scopes `openid email profile` | `immich-config/IMMICH_CONFIG_JSON` (secret extracted by `immich-oauth-secret.service`) | `services.immich.settings.oauth` in `modules/apps/immich.nix`: issuerUrl, clientId, buttonText; client secret in the JSON blob |
| Vaultwarden (oidcwarden fork) | vaultwarden | OIDC client, authority `.../application/o/vaultwarden/` | OAuth2 provider + application `vaultwarden` | email (SSO_SIGNUPS_MATCH_EMAIL), `offline_access` (refresh); scopes `email profile openid offline_access` | `vaultwarden/VAULTWARDEN_SSO_CLIENT_ID`, `vaultwarden/VAULTWARDEN_SSO_CLIENT_SECRET` | `SSO_AUTHORITY` in `modules/apps/vaultwarden.nix`; client id/secret |
| qui (own login) | qui | OIDC client `qui-oidc`, redirect `https://qui.<domain>/api/auth/oidc/callback` | OAuth2 provider + application `qui-oidc` | standard OIDC identity | `qui-oidc/QUI_OIDC_CLIENT_ID`, `qui-oidc/QUI_OIDC_CLIENT_SECRET` | `QUI__OIDC_ISSUER` and the `--add-host=authentik.<domain>` entry in `modules/apps/music/qui.nix` |
| SFTPGo (WebDAV/web client) | files | OIDC client `files-oidc`, redirect `https://files.<domain>/web/oidc/redirect` | OAuth2 provider + application `files` | `preferred_username` must equal the EXISTING SFTPGo username (users are created by hand; no admin mapping) | `files/FILES_OIDC_CLIENT_SECRET` | `config_url` in `modules/apps/files.nix`; `wants/after = podman-authentik-server` ordering and the retry-until-discovery workaround |
| Caddy forward auth: Navidrome | navidrome | `forward_auth` to embedded outpost (`/outpost.goauthentik.io/auth/caddy`), bypass `/rest`, `/rest/*`, `/share`, `/share/*` with identity headers stripped | Proxy provider (forward single) + application, on embedded outpost | header `X-authentik-username` becomes the Navidrome login (`ReverseProxyUserHeader`, whitelist 127.0.0.1/32) | none | `ReverseProxyUserHeader` in `modules/apps/music/navidrome.nix`; usernames must equal Navidrome's existing users |
| Caddy forward auth: lidarr (cellarr) | lidarr | same, also `/applemusic*` when the decryptor is enabled | Proxy provider + application | none (gate only) | none | none in the app |
| Caddy forward auth: octo | octo | same, bypass `/rest`, `/rest/*` (Subsonic clients) | Proxy provider + application | none (gate only) | none | none in the app |
| Caddy forward auth: qui | qui | same (site-wide gate, in addition to qui's own OIDC) | Proxy provider + application | none (gate only) | none | none in the app |
| Caddy forward auth: dashboard | dash | same, no bypass; backend also requires the admin group | Proxy provider + application `dashboard` (manual, `docs/dashboard.md`) | `X-Authentik-Username`, `X-Authentik-Groups` (pipe-separated) must contain `authentik Admins` (`homelab.dashboard.adminGroup`, `modules/apps/dashboard/server.py` `admin()`) | none | header names and the group name and separator in `server.py` and `dashboard.nix`; docs/dashboard.md "Authentik side" section |
| Shared Caddy helpers | all protected hosts | `modules/apps/lib.nix`: `akUpstream`, `akHeaders` (12 headers), `outpostHandle`, `forwardAuth`, `stripAuthHeaders`, `protectedSite` | n/a | n/a | n/a | the whole helper is IdP specific and is the main code change |
| Authentik itself | authentik | Caddy vhost to 9000; `networking.hosts` maps the public name to 127.0.0.1 so host-network containers resolve it; port 443 opened on the container network (`net.nix`) for OIDC discovery | n/a | n/a | `authentik/AUTHENTIK_SECRET_KEY`, `authentik/AUTHENTIK_DB_PASSWORD`, `authentik/SMTP_HOST`, `SMTP_PORT`, `SMTP_USERNAME`, `SMTP_PASSWORD`, `SMTP_FROM` | rate-limit host list (`security.nix` `rateLimitedHosts` contains `authentik`), Postgres (`postgres.nix`: database, role, password service, `postgresqlBackup-authentik`, sanoid/syncoid of `rpool/apps/authentik`), `disko.nix` dataset `apps/authentik`, `restore-after-install.sh`, `gaming.nix` and `homelab-gaming.py` "never touched" lists, dashboard name matching, `update-images.rules` (patch-only), `update/flagged.txt`, README, storage docs |

Not Authentik consumers: Notesnook (own auth), Wolf/gaming, qBittorrent, slskd, SFTP.

Authentik features actually used (inferred from the repo, the live provider list is only visible through
`ak shell` which this research did not run): 2FA for the owner account (docs/testing.md mentions TOTP), flows with
authorization flows per provider, an email stage (SMTP for recovery and notifications), property mappings for the
`immich_quota` and `immich_role` claims, group `authentik Admins`, brands (default), the embedded outpost. Not used
per the data map: blueprints, media, custom templates, LDAP, SAML. Retired-app providers (Nextcloud, Memos,
Pelican, PeerTube, Bookdl, retired proxy hosts) still exist and are only reported by smoke check `authentik.stale`;
they do not need migrating.

Smoke test and tooling that reference Authentik (`scripts/smoke-test.sh`, `scripts/check-parity.sh`):

| Check | What it does | Change needed |
|---|---|---|
| `auth.<h>` (AUTH_HOSTS: lidarr navidrome qui octo dash) | unauthenticated GET expects 30x to a URL containing `authentik` or `outpost.goauthentik.io`, or 401 | match the new IdP host / callback path |
| `auth.<h>.spoof` | forged `X-Authentik-Username` and `Remote-User` must not bypass | forge the new header names too (keep the old ones) |
| `auth.<h>.outpost` | `/outpost.goauthentik.io/ping` open | replace with the new injected callback path check |
| `subsonic.<h>.bypass/.spoof/.share` | `/rest` and `/share` bypass, forged header ignored, `/share` not redirected to `*authentik*` | new header name, new IdP host pattern |
| `vw.sso`, `vw.sso-start`, `immich.sso`, `qui.sso`, `qui.sso-start`, `sftpgo.sso`, `sftpgo.sso-start` | OIDC discovery and `authz_flow` (`AKH=https://authentik.$DOMAIN/application/o/authorize/`, success = 302 to `/if/flow/`) | `authz_flow` and `AKH` are Authentik specific: need the new authorize endpoint URL and success criteria (302 to the new login page, no redirect-URI error) |
| `authentik.live/.ready/.outpost/.forward/.email-env` | health and outpost | replace with `<idp>.health`, forward-auth probe, SMTP check |
| `authentik.proxy.<h>`, `authentik.oauth.<h>`, `authentik.stale` | `podman exec authentik-server ak shell`, lists providers and redirect URIs | replace with a check against the new IdP admin API (read-only API key) or drop; `authentik.stale` and its `report-only:` line in `modules/base/log-watcher/smoke-ignore.txt` go away |
| `dash.*` | send `X-Authentik-Groups: authentik Admins` | new header and group name |
| `navidrome.proxy-auth` | sends `X-authentik-username` on loopback | new header name |
| `CONTAINERS` list, `STATIC_HOSTS` (contains `authentik`), `sys.postgres-dbs` (expects `authentik,immich,vaultwarden`), the db loop at line 936 | | remove / rename after decommission |
| `check-parity.sh` | asserts `/application/o/<slug>/` issuers, `outpost.goauthentik.io` in vhosts, `authentik.env`, `ReverseProxyUserHeader == X-authentik-username` | update to the new issuer paths and header |

## 2. Candidates

Versions are from this flake's nixpkgs (`nix eval`) and the GitHub API on 2026-12-12.

| | Rauthy | Kanidm | Pocket-ID (comparison) |
|---|---|---|---|
| Language / license | Rust, Apache-2.0 | Rust, MPL-2.0 | Go, BSD-2-Clause |
| Upstream release | v0.38.3 (2026-12-11), releases every few days | v1.12.3 (2026-12-08), releases every 2 to 3 weeks | v3.0.0 (2026-12-10) |
| nixpkgs | `pkgs.rauthy` 0.37.2 (behind upstream), NO `services.rauthy` module | `kanidm_1_10` 1.10.5 and `kanidm_1_11`, `kanidm_1_12` exist; `kanidm_1_8` and `_1_9` are EOL-removed; `services.kanidm` module exists with declarative `provision` (groups, persons, oauth2 systems), no default package (must pick a versioned one) | `pkgs.pocket-id` 2.19.3 and `services.pocket-id` |
| Forward auth for Caddy | NATIVE: `/auth/v1/clients/{id}/forward_auth` plus an injected `/callback` ("advanced forward auth"; examples for Traefik and nginx only, none for Caddy; Caddy's `forward_auth` directive should be able to use it, UNVERIFIED, needs a proof of concept). Optional identity headers (`x-forwarded-user`, `-groups`, `-roles`, `-email`, names configurable) | NONE. Docs only list OAuth2 Proxy and Vouch Proxy as the route (an extra oauth2-proxy process, `pkgs.oauth2-proxy` 7.15.6 and `services.oauth2-proxy` available) | NONE native (relies on a proxy sidecar) |
| OIDC | authorization code, PKCE S256, refresh tokens, client credentials, device code, DPoP, token exchange, per-client signing algorithm (default ed25519, RS256 selectable), custom scopes and typed user attributes mapped into claims (fits `immich_quota`, `immich_role`), groups and roles, SCIM client | authorization code with PKCE S256 REQUIRED by default (can be disabled per client), ES256 by default (RS256 only via `warning-enable-legacy-crypto` per client), groups via scope maps and `groups`/`groups_name` claims, custom claim maps; `preferred_username` is the SPN (`name@domain`) unless `prefer-short-username` is set | OIDC only, passkey-only login, groups claim, no TOTP/password |
| Passkeys / MFA | WebAuthn passkeys, password plus security key, passkey-only accounts (UV required), TOTP is NOT its focus (verify), MFA header exposed | passkeys, TOTP, password plus MFA, credential-reset links, attested passkeys | passkeys only |
| Admin UI | web admin UI (clients, users, groups, roles, scopes, attributes, sessions, events/audit, API keys, Swagger), user self-service | web UI for self-service and credential reset; admin is mostly the `kanidm` CLI | small web UI |
| Users and groups | web UI, REST API, bootstrap JSON for API keys and clients, open registration optional, LDAPS read-only server, PAM/NSS | CLI and API, declarative via the NixOS module (`services.kanidm.provision`), LDAP read-only, RADIUS, PAM/NSS, sync from FreeIPA/LDAP | web UI |
| Import from Authentik | NO importer. Users must be re-created (REST API or admin UI, scriptable from an Authentik user export of username, email, groups). Passwords and MFA cannot be migrated (Authentik hashes and TOTP secrets are not importable); users set a new password or passkey via the activation email | NO importer except LDAP/FreeIPA sync. Same re-creation of persons and groups (CLI or `provision`); passwords and MFA cannot be migrated; users get credential-reset links | NO |
| Database | embedded Hiqlite (Raft SQLite) by default, or PostgreSQL | embedded SQLite (own format, not Postgres) | SQLite or Postgres |
| Memory | documented by upstream: Hiqlite single instance about 57 MB, Postgres-based about 35 MB (with allocator tuning, small user set; https://github.com/sebadob/rauthy `book/src/intro.md`) | no official figure found; community reports tens of MB (unverified) plus an oauth2-proxy per forward-auth setup | small (Go), figure not checked |
| TLS | listens plain HTTP behind a proxy (`proxy_mode`, trusted proxy list) | server REQUIRES its own TLS cert and key even behind a proxy (`tls_chain`, `tls_key`); Caddy must proxy to HTTPS and trust that cert | plain HTTP |
| Maturity / security | single maintainer (sebadob), independent audit by Radically Open Security (NGI Zero, findings fixed in 0.32.1), fast releases; many advisories in 2026 (unauthenticated DoS published 2026-12-11, high; open redirect, WebAuthn binding, refresh-token cross-client, all fixed). Pre-1.0 (0.x): breaking config changes per release (see CHANGELOG) | several maintainers, long-running (since 2019), much larger user base (5.6k stars vs 1.5k), formal security policy; also 2026 advisories including one critical (authenticated arbitrary DB write, May) and several high unauthenticated DoS (SCIM/LDAP parser), fixed | young, popular, but not a full IdP |

Sources: https://github.com/sebadob/rauthy (book: `intro.md`, `work/forward_auth.md`, `config/backup.md`,
`config/passkeys.md`, `config/bootstrap.md`, `work/custom_scopes_attributes.md`, `CHANGELOG.md`), its advisories at
https://github.com/sebadob/rauthy/security/advisories ; https://github.com/kanidm/kanidm (book:
`integrations/oauth2.md`, `integrations/oauth2/examples.md` "OAuth2 Proxy"), advisories at
https://github.com/kanidm/kanidm/security/advisories ; https://github.com/pocket-id/pocket-id.

## 3. Recommendation: Rauthy

Deciding facts:

1. Only Rauthy has a NATIVE forward-auth endpoint
   (https://raw.githubusercontent.com/sebadob/rauthy/main/book/src/work/forward_auth.md). Five of the nine consumers
   (lidarr, octo, qui site gate, navidrome, dash) are Caddy forward auth. With Kanidm every one of them needs an
   oauth2-proxy instance (or one shared instance plus per-host config), which adds the processes and attack
   surface we are trying to remove, and Kanidm's docs state it has no native support.
2. Memory: upstream documents about 35 to 57 MB for the whole IdP
   (https://raw.githubusercontent.com/sebadob/rauthy/main/book/src/intro.md) against Authentik's measured
   hundreds of MB (section 6). Kanidm is also small but the oauth2-proxy sidecar and TLS plumbing reduce the gain.
3. OIDC fit for the existing clients: per-client RS256 (Immich is pinned to RS256), PKCE optional per client
   (Vaultwarden fork, SFTPGo, qui), refresh tokens, typed custom attributes mapped to claims (`immich_quota`,
   `immich_role`). Kanidm defaults (mandatory PKCE, ES256, SPN as `preferred_username`) each need a legacy
   override per client (`warning-enable-legacy-crypto`, `prefer-short-username`), and `preferred_username` matters
   for SFTPGo and Navidrome user matching.
4. Operations: no NixOS module for Rauthy, but it is one static binary or a pinned image
   (`ghcr.io/sebadob/rauthy:<tag>`, which the repo already knows how to pin by digest and update via
   `update-images.py`). Config is one TOML plus env, bootstrap JSON can pre-create clients, API keys and the admin.
   Kanidm has the better NixOS story (module with declarative provisioning of groups and OAuth2 clients), which is
   its main advantage.
5. Risk: Rauthy is single-maintainer, pre-1.0 and had a high-severity unauthenticated DoS published 2026-12-11
   (GHSA-8m35-jwfx-w547) and more than a dozen advisories this year. nixpkgs 0.37.2 is behind (0.38.3), so run the
   pinned upstream image, not `pkgs.rauthy`, and treat updates as security-relevant (the nightly updater handles
   images; the update rule for it should be `patch-only` like Authentik until the owner is comfortable).
   If the owner weighs maturity and bus factor above forward-auth convenience, Kanidm plus oauth2-proxy is the
   conservative alternative (Kanidm has multiple maintainers and a longer track record).

Trade-offs accepted with Rauthy: no password or MFA import (every user re-enrolls), forward-auth with Caddy is
unproven here (needs a PoC), passkey RP ID is permanent, 0.x config churn, TOTP support to be confirmed.

Fallback if the Caddy PoC fails: Rauthy as a plain OIDC provider plus `services.oauth2-proxy` for the forward-auth
hosts (same shape Kanidm would need), which still saves the Authentik memory.

## 4. Migration plan

### Owner decisions required (blocking; do not start before they are answered)

| # | Decision | Why it is the owner's | Recommendation |
|---|---|---|---|
| D1 | NEW public hostname for the IdP (for example `id.<domain>`) and its DNS record plus certificate | AGENTS.md: new public hostnames and DNS need the owner | approve one name; keep `authentik.<domain>` until decommission |
| D2 | Passkey RP ID. It can never change without every user re-enrolling | permanent choice | use the parent domain `sandstorm.chat` if Rauthy accepts it (so a later host rename keeps passkeys), otherwise the new host name |
| D3 | Rauthy database: embedded Hiqlite (dataset `rpool/apps/rauthy`, covered by sanoid and syncoid, plus Rauthy's built-in nightly backup) or the shared PostgreSQL (nightly dump 02:30, but couples IdP start order to Postgres) | design trade-off | Hiqlite on its own dataset |
| D4 | Re-enrollment: how many users exist and who they are (not read by this research). Passwords and MFA cannot be imported | people-facing | owner supplies the list, or we export usernames, emails and groups from Authentik read-only |
| D5 | Keep Authentik read-only for N days after cutover (dump kept, containers stopped) | retention | N = 14 days stopped, dump kept 90 days |
| D6 | SMTP: reuse the existing relay credentials for the new IdP (activation and recovery mail) | reuse of an external service | reuse the same account |
| D7 | Accept the single-maintainer risk, or choose Kanidm plus oauth2-proxy instead | risk appetite | Rauthy |

### Phases

1. Proof of concept off the live path (built as the loopback trial, `docs/rauthy-trial.md`) (no DNS, no live users): run the pinned Rauthy image on a loopback port, no
   Caddy vhost, test with `curl --resolve` / SSH tunnel and a throw-away Caddy on another port. Verify: Caddy
   `forward_auth` against `/auth/v1/clients/<id>/forward_auth` with `redirect_state=302` and the injected callback;
   header names and the groups separator (the dashboard splits on `|`); Immich RS256; Vaultwarden refresh with
   `offline_access`; `preferred_username` value equals the old username (SFTPGo, Navidrome); TOTP availability;
   `GET /.well-known/openid-configuration` reachable from containers.
2. Parallel run: add `modules/apps/rauthy.nix` (container pinned by tag and digest, dataset `rpool/apps/rauthy` in
   `disko.nix`, tmpfiles, Caddy vhost on the NEW hostname with the existing rate limit, CrowdSec log parsing
   (`security.nix`), sops keys below, `homelab.security.rateLimitedHosts` entry). Authentik stays untouched.
   Declare the new check names in the smoke test as WARN-free before anything depends on them.
3. Create users and groups in Rauthy by API or UI from the Authentik export (username, email, groups; group
   `rauthy_admin` and a group for the dashboard admin). Owner activates each account (email link) and registers a
   passkey. Create one Rauthy client per app (list below).
4. Cut over app by app (table). Each cutover is one small commit, `nixos-rebuild test`, then `switch`, smoke test,
   so rollback is `git revert` + switch (or `nixos-rebuild switch --rollback`). Authentik keeps running throughout, so
   rollback of any single app never needs a restore.
5. Decommission (section 5) after all apps ran on Rauthy for several days.

### Cutover order, rollback per app

| Step | App | Change | Risk | Rollback |
|---|---|---|---|---|
| 1 | files (SFTPGo) | `config_url`, `client_id`, secret file; web login only, WebDAV uses its own credentials and is unaffected | lowest: nothing else depends on it; users must already exist in SFTPGo with matching `preferred_username` | revert `files.nix` (SFTPGo exits if discovery fails, keep the retry loop and point `wants/after` at the new IdP) |
| 2 | qui OIDC | `QUI__OIDC_ISSUER`, client id and secret, `--add-host` for the new name; the site gate stays on Authentik until step 5 | low: qui has its local login | revert `qui.nix` |
| 3 | Immich | `issuerUrl`, `clientId`, secret in `IMMICH_CONFIG_JSON`, RS256 client, `immich_quota`/`immich_role` attributes; verify first login by email matches the existing user (oauthId link) with a test user | medium: mobile app OAuth redirect; local password login for the admin stays as break-glass | revert `immich.nix` and the sops value |
| 4 | dash (pilot for forward auth) | replace `l.protectedSite` helper for this host with the Rauthy forward-auth variant, new header names/group in `server.py` | low: failure only locks the dashboard (SSH is the break-glass) | revert `dashboard.nix` and `server.py` |
| 5 | octo, lidarr, qui site gate | same helper, `/rest` bypass for octo keeps stripping BOTH old and new identity headers | medium | revert per host (helper takes a per-host switch during the transition) |
| 6 | Navidrome | new `ReverseProxyUserHeader`, bypass `/rest`, `/share` unchanged; usernames must equal existing Navidrome users or play history is lost | high (Subsonic clients, play history) | revert `navidrome.nix` and the Caddy host |
| 7 | Vaultwarden | `SSO_AUTHORITY`, client id and secret. The `sub` changes, so existing SSO links of users no longer match: with `SSO_SIGNUPS_MATCH_EMAIL=true` an existing account is re-linked only if it has no SSO link, so the SSO identifier rows of the vault users probably have to be cleared first (verify on a COPY of the database with a test user). Master-password login keeps working (`SSO_ONLY=false`), so nobody loses their vault | highest: do last, backup first, announce a maintenance slot | revert `vaultwarden.nix` and restore the pre-change database dump taken just before |

Forward-auth change in `lib.nix`: keep `protectedSite` signature, add an IdP selector so hosts can move one at a
time; the injected callback path (for example `/oidc/rauthy/callback`) must not collide with an app route; strip
both header families on bypass paths; keep `trusted_proxies private_ranges`.

Rauthy clients to create: `immich` (RS256, redirect `https://immich.<domain>/auth/login`,
`https://immich.<domain>/user-settings`, mobile redirect), `vaultwarden`, `qui`, `files`, plus one forward-auth
client per protected host (`navidrome`, `lidarr`, `octo`, `qui`, `dash`) with allowed origin and absolute first
redirect URI at the injected callback, PKCE off. The exact Immich redirect list must be copied from the current
Authentik provider (the repo only stores the mobile one) by the owner or read from the provider read-only.

### What the owner does by hand

| Task | Detail |
|---|---|
| Decide D1 to D7 | above |
| DNS | create the A/AAAA record for the new hostname (router/DNS is the owner's) |
| Secrets | add to `secrets/secrets.yaml` with `sops` (names only): `rauthy/RAUTHY_ENC_KEY` (Rauthy encryption key, generate once and also store in the offline recovery material, losing it makes the DB unreadable), `rauthy/RAUTHY_ADMIN_PASSWORD` (bootstrap), `rauthy/SMTP_*` (reuse of the existing values), per-client secrets `rauthy/IMMICH_CLIENT_SECRET`, `rauthy/VAULTWARDEN_SSO_CLIENT_SECRET`, `rauthy/QUI_CLIENT_SECRET`, `rauthy/FILES_CLIENT_SECRET` (Vaultwarden, qui, files may keep their client ids and the existing `vaultwarden/*`, `qui-oidc/*`, `files/*` keys, with new secret values), plus API key for read-only smoke checks `rauthy/SMOKE_API_KEY`. Only add keys that are declared, never declare a key that is not in the file |
| Re-enroll | each user activates the account from the email and registers a passkey (and TOTP if supported); admins re-enroll first |
| Immich | check the OAuth redirect list; each Immich user logs in once via SSO |
| Vaultwarden | each user signs in via SSO once; confirm the vault opens with the master password |
| Approve | removal of Authentik providers/containers (section 5) |

### Smoke-test changes (`scripts/smoke-test.sh`, `check-parity.sh`, `docs/testing.md`)

1. Add `rauthy.health` (`/auth/v1/health`), `rauthy.ready`, `rauthy.smtp`, `rauthy.backup-age` (Hiqlite backup or
   dataset replica age), and a read-only API check that the expected clients exist (replaces `authentik.proxy.*` and
   `authentik.oauth.*`, using `rauthy/SMOKE_API_KEY`).
2. Generalise `authz_flow` and `AKH` to the new authorize endpoint; success = 302 to the Rauthy login page, failure =
   redirect-URI error text. Update `auth.<h>` patterns, the `.spoof` checks (forge the new header names too),
   `subsonic.*`, `dash.*`, `navidrome.proxy-auth` for the new header and group names.
3. During the transition accept either IdP per host (a per-host variable), then remove the Authentik branches.
4. Remove `authentik.*` checks, `authentik.stale` (and its `report-only:` line in `smoke-ignore.txt`), the `authentik`
   entries in `CONTAINERS`, `STATIC_HOSTS`, `sys.postgres-dbs` expectation and the db loop; update `check-parity.sh`.
5. Update `docs/testing.md` (manual checklist item 1), `docs/dashboard.md` ("Authentik side" section), `README.md`,
   `docs/storage.md`, `docs/migration-data-map.md`, `docs/gaming.md`, `secrets/README.md`, `scripts/update-images.rules`
   (new rule for the Rauthy image), `update/flagged.txt`, `restore-after-install.sh`.

## 5. Decommissioning Authentik (only after the owner approves, N days after the last cutover)

1. Confirm nothing references it: `grep -ri authentik modules scripts docs` only shows history, smoke test green for
   several days, no hits for `authentik.<domain>` in the Caddy access log for at least 7 days.
2. Take a final `pg_dump -Fc authentik` (the nightly `postgresqlBackup-authentik` dump already exists) and copy it
   with `/srv/apps/authentik` to the backup tier; keep for N days (D5) in `/tank/backups/postgres` (not in git).
3. Stop and remove: `podman-authentik-server`, `podman-authentik-worker`, `modules/apps/authentik.nix` (import in
   `modules/apps/default.nix`), the Caddy vhost, `networking.hosts` entry, the `net.nix` 443 note, `security.nix`
   rate-limit entry, `postgres.nix` (database, role, password statement, `postgresqlBackup-authentik`), the
   `disko.nix` dataset `apps/authentik` (dataset destroy is a destructive ZFS operation: owner approves the exact
   dataset in chat), `docs/storage.md` row, `gaming.nix` / `homelab-gaming.py` wording, `update-images.rules`,
   `update/flagged.txt`, `README.md`.
4. sops keys to remove with `sops` (names): `authentik/AUTHENTIK_SECRET_KEY`, `authentik/AUTHENTIK_DB_PASSWORD`,
   `authentik/SMTP_HOST`, `SMTP_PORT`, `SMTP_USERNAME`, `SMTP_PASSWORD`, `SMTP_FROM`. Remove the declarations first,
   then the values, so activation never sees a declared key that is missing. Keep `AUTHENTIK_SECRET_KEY` and the dump
   until the dump is deleted, since the dump is unusable without it.
5. Drop the PostgreSQL database `authentik` and role only after the retention period and with the owner's approval.
6. DNS: remove the `authentik.<domain>` record (owner).

## 6. Expected savings

Owner's figure: Authentik server and worker use about 1 GB including swap. A read-only `ps` sample on 2026-12-12 of
processes belonging to the two containers plus their database sessions summed to about 0.5 GiB RSS (the unit
cgroups of rootful podman containers do not show the container memory, so this is an approximation). Rauthy is
documented at about 35 to 57 MB. Expected saving: roughly 0.4 to 0.9 GB of RAM and swap pressure (the host currently
has about 2.5 GB available of 24 GB with 2.5 GB swap in use), a dozen idle PostgreSQL connections, one dataset, two
containers, and the nightly dump of the `authentik` database. Cost: a new single-maintainer component that needs
quick security updates.

## 7. Blockers and open questions

1. Caddy compatibility of Rauthy's advanced forward auth is undocumented (examples: Traefik, nginx): the proof of
   concept in phase 1 decides between native forward auth and the oauth2-proxy fallback.
2. The live Authentik configuration (user count, property mappings for `immich_quota`/`immich_role`, exact Immich
   redirect URIs, which users have TOTP/WebAuthn) was not read: it needs `ak shell` or the admin UI, which this
   research did not use. Needed for D4 and the client definitions.
3. TOTP support in Rauthy and the groups header separator are unverified; Vaultwarden SSO re-linking and Immich
   account linking by email after the `sub` change must be tested on copies.
4. D1 (new hostname, DNS) is required before any parallel run is exposed.

## 8. Cutover runbook (owner approved 2026-12-15)

Owner decisions of 2026-12-15: replace Authentik with Rauthy (D7). D1 `id.sandstorm.chat` (wildcard DNS exists, certificate
by Caddy ACME). D2 passkey RP ID `sandstorm.chat`. D3 embedded Hiqlite on its own dataset `rpool/apps/rauthy`. D4 the only
user is the owner (one admin account, nothing imported). D5 Authentik stays stopped 14 days after the last cutover, its dump
is kept 90 days. D6 the SMTP relay of Vaultwarden is reused. The module is `modules/apps/rauthy.nix`, option
`homelab.rauthy.enable` (default false: nothing is declared while it is off). Checks: `scripts/smoke-test.sh --only rauthy`
(SKIP while disabled). The trial (`docs/rauthy-trial.md`) is independent and stays until Authentik is gone.

First app: files (SFTPGo, step 1 of the table in section 4: lowest risk, nothing else depends on it, WebDAV uses its own
credentials and is unaffected). All other apps stay on Authentik. Everything below is done by the lead in the maintenance
window (`homelab-maintenance-window`, not while gaming), commit by commit, `nixos-rebuild test` before `switch`.

### What the module does (reference)

Container `rauthy` (same image pin and `patch-only` rule as the trial) on the host network, HTTP on `127.0.0.1:18450`, Hiqlite
raft/api on `18451`/`18452` (loopback), data `/srv/apps/rauthy/data` (user 10001, mode 0700). Caddy vhost `id.<domain>`: no forward
auth, access log `access-id.<domain>.log` (0640, parsed by CrowdSec), the shared rate limit (200 per 2 s per client IP).
`PUB_URL=id.<domain>`, `PROXY_MODE=true`, `RP_ID=<domain>`, `RP_ORIGIN=https://id.<domain>:443`, `OPEN_USER_REG=false`.
`clients.json` (declared in the module, currently the client `files`: RS256, redirect `https://files.<domain>/web/oidc/redirect`)
is rendered from a sops template and re-applied on every start (`BOOTSTRAP_RECONCILE=true`), so clients are created by Nix, not
by hand. Mail uses `vaultwarden/SMTP_*` (STARTTLS). Issuer: `https://id.<domain>/auth/v1/` (with the trailing slash, clients
compare it byte for byte). The first start on an empty database creates the admin from `BOOTSTRAP_ADMIN_EMAIL` /
`BOOTSTRAP_ADMIN_PASSWORD`; later changes to those keys do not touch the existing admin.

### Step 0: prerequisites (before any commit)

1. DNS: `getent hosts id.sandstorm.chat` answers (wildcard). Ports 80 and 443 reach Caddy as for the other sites.
2. Dataset (a plain `create`, nothing destroyed; the new dataset is picked up by sanoid and syncoid because both are recursive on
   `rpool/apps`; the replica appears with the next hourly syncoid run):
   ```
   zfs create -o mountpoint=/srv/apps/rauthy rpool/apps/rauthy
   zfs get -H -o value mountpoint,recordsize rpool/apps/rauthy      # /srv/apps/rauthy, 16K (inherited)
   ```
3. New sops keys, group `rauthy` (names only; all random except the admin email, which only the owner knows). The values are
   generated into sops without printing them. Run as root in the live clone `/root/homelab`:
   ```
   export SOPS_AGE_KEY_FILE=/var/lib/sops-nix/key.txt
   set_key() { sops set secrets/secrets.yaml "[\"rauthy\"][\"$1\"]" "$(jq -Rn --arg v "$2" '$v')"; }
   rnd() { openssl rand -base64 192 | tr -dc 'A-Za-z0-9' | head -c "$1"; }
   id=$(openssl rand -hex 4)
   set_key ENC_KEYS "$id/$(openssl rand -base64 32)"
   set_key ENC_KEY_ACTIVE "$id"
   set_key HQL_SECRET_RAFT "$(rnd 40)"
   set_key HQL_SECRET_API "$(rnd 40)"
   set_key BOOTSTRAP_ADMIN_PASSWORD "$(rnd 28)Aa1-"
   set_key FILES_CLIENT_SECRET "$(rnd 64)"
   read -r -p "owner email: " m; set_key BOOTSTRAP_ADMIN_EMAIL "$m"; unset m
   ```
   Names: `rauthy/ENC_KEYS`, `rauthy/ENC_KEY_ACTIVE`, `rauthy/HQL_SECRET_RAFT`, `rauthy/HQL_SECRET_API`,
   `rauthy/BOOTSTRAP_ADMIN_EMAIL`, `rauthy/BOOTSTRAP_ADMIN_PASSWORD`, `rauthy/FILES_CLIENT_SECRET`. Tell the owner: store
   `rauthy/ENC_KEYS` in the offline recovery material too (losing it makes the Rauthy database unreadable); the owner reads it
   with `sops -d --extract '["rauthy"]["ENC_KEYS"]' secrets/secrets.yaml` on their own terminal, not in this chat. If `sops set`
   is not available in the installed sops, edit with `sops secrets/secrets.yaml` and add the group by hand. Check the key
   NAMES only: `grep -A8 '^rauthy:' secrets/secrets.yaml | cut -d: -f1`.
4. Commit the new `secrets.yaml` (names only visible) and push before the next step.

### Step 1: enable Rauthy (commit 1, `Doctor: none`)

1. `hosts/awesomemediaserver/disko.nix`: next to the other app datasets add
   ```
   "apps/rauthy" = {
     type = "zfs_fs";
     mountpoint = "/srv/apps/rauthy";
   };
   ```
   (the module asserts that this dataset is declared; the dataset already exists from step 0 so disko is not run).
2. `modules/apps/default.nix`: `homelab.rauthy.enable = true;` (next to the trial line).
3. `nixos-rebuild test --flake path:/root/homelab#awesomemediaserver`, then watch:
   `journalctl -u podman-rauthy -b --no-pager | grep -E "Initializing empty|bootstrap|Migrated|ERROR|panic"`.
   Expected: "Initializing empty production database", "Migrated 1 clients", then listening on 127.0.0.1:18450. Then
   `curl -s https://id.sandstorm.chat/auth/v1/.well-known/openid-configuration | jq -r .issuer` gives `https://id.sandstorm.chat/auth/v1/`
   (the certificate is requested on first use; if the first call fails, wait a minute and read `journalctl -u caddy`).
4. `scripts/smoke-test.sh --only rauthy` all PASS (`rauthy.snap`/`rauthy.replica`/`rauthy.backup` may WARN or FAIL for up to one
   hour until the first sanoid run, the next hourly syncoid run and the 02:30 Hiqlite backup; do not accept a FAIL after that), then
   `nixos-rebuild switch`, commit, push.
5. Check the CrowdSec parse: `cscli metrics | grep access-id` shows the new log.

If the first start fails with a panic or a rejected setting: `systemctl stop podman-rauthy`, read the log, fix the module, and
because the database is initialised only once, empty the data directory before the retry
(`find /srv/apps/rauthy/data -mindepth 1 -delete`; this is the new dataset, nothing else lives there, and it is safe ONLY as
long as no passkey was enrolled yet).

### Step 2: the owner enrolls the passkey (browser, owner present)

1. Owner opens `https://id.sandstorm.chat/auth/v1/admin` and logs in as the admin e-mail. Password: either the owner uses
   "forgot password" (mail through the relay; this also proves D6) or reads `rauthy/BOOTSTRAP_ADMIN_PASSWORD` from sops on their
   own terminal.
2. Account settings, Passkeys, register a passkey (platform authenticator or security key; register a second one as a spare).
   This is the check of decision D2: if the browser reports an origin or RP ID error, STOP and tell the owner. No other
   account depends on it yet, so the RP ID can still be changed (`RP_ID=id.<domain>` in `modules/apps/rauthy.nix`, empty the data
   directory as in step 1, restart) BEFORE the first passkey exists; after that it is permanent.
3. Log out and log in again with the passkey only. Set the admin user's preferred username (Users, the account, edit) to the
   owner's EXISTING SFTPGo username: SFTPGo matches `preferred_username` to its users, and creates none on first login.
   Without a preferred username Rauthy falls back to the e-mail address, which will not match.
4. Optional but recommended: in the admin UI make sure the account is passkey-only (no password login) once both passkeys work.

### Step 3: cut over files (commit 2, `Doctor: none`; rollback = revert the commit and switch)

`modules/apps/files.nix`:
```
-            config_url = "https://authentik.${domain}/application/o/files/";
-            client_id = "files-oidc";
-            client_secret_file = config.sops.secrets."files/FILES_OIDC_CLIENT_SECRET".path;
+            config_url = "https://id.${domain}/auth/v1/";
+            client_id = "files";
+            client_secret_file = config.sops.secrets."rauthy/FILES_CLIENT_SECRET".path;
```
and, next to the existing `sops.secrets."files/FILES_OIDC_CLIENT_SECRET"` block (keep that one until Authentik is removed),
```
sops.secrets."rauthy/FILES_CLIENT_SECRET" = { owner = "sftpgo"; restartUnits = [ "sftpgo.service" ]; };
```
and in `systemd.services.sftpgo` replace `podman-authentik-server.service` by `podman-rauthy.service` in `wants` and `after`
(SFTPGo exits when discovery fails; the retry loop stays). `scripts/smoke-test.sh` (`sftpgo.sso-start`) and
`scripts/check-parity.sh` (`sftpgo.oidc`) already accept both issuers. Then:
1. `nixos-rebuild test`, `systemctl status sftpgo`, `journalctl -u sftpgo -b | tail` (no discovery error).
2. `scripts/smoke-test.sh --only apps,parity,rauthy`: `sftpgo.sso-start.flow` PASS, `sftpgo.propfind` unchanged, `rauthy.*` PASS.
3. Owner, browser: `https://files.sandstorm.chat/web/client/login`, the OpenID Connect button, passkey at Rauthy, land in the
   SFTPGo web client as the owner's own user with the existing home directory. Also confirm the WebDAV user still works
   (smoke `sftpgo.propfind`).
4. `nixos-rebuild switch`, full `scripts/smoke-test.sh`, commit, push.

Rollback of this step: revert the files commit and switch (Authentik still serves the old client `files-oidc`, nothing there
was changed). Rollback of Rauthy itself: set `homelab.rauthy.enable = false` and switch; the dataset and the sops keys stay.

### After the first cutover

Observe for several days: `scripts/smoke-test.sh --only rauthy`, `journalctl -u podman-rauthy`, memory of the container, mail
events to the admin address. Then continue with step 2 of the table in section 4 (qui OIDC): one more client in `clients` of
`modules/apps/rauthy.nix` plus one more `rauthy/<APP>_CLIENT_SECRET` key per app. Forward-auth hosts need the per-host client
shape proven in the trial (`docs/rauthy-trial.md`, absolute first redirect URI, no PKCE) and the helper change in `lib.nix`.
Unverified until the first run (written from the 0.38.3 book, not executed): `BOOTSTRAP_RECONCILE`, `RP_ORIGIN` with an
explicit `:443`, `RP_ID` as the parent domain, the SMTP settings with the Vaultwarden values (the `SMTP_FROM` format may need
`Name <address>`), and RS256 in the bootstrap client.
