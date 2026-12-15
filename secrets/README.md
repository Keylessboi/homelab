# Secrets

All secrets live in ONE sops-encrypted file, `secrets/secrets.yaml` (age; recipients in
`.sops.yaml`: the host key and the owner's offline recovery key). It was exported once from the
old k3s cluster (Doppler / Kubernetes Secrets); Doppler is retired. The encrypted file is safe in
the public repo; plaintext never is, and never reaches the Nix store. The mechanism is
`modules/base/secrets.nix` (sops-nix). Until `secrets/secrets.yaml` exists, the flake points at
this README so CI still evaluates (`validateSopsFiles = false`); a real build/activation without
the file fails in `sops-install-secrets`.

Edit: `sops secrets/secrets.yaml`, commit, `nixos-rebuild switch`. Consumers are restarted
automatically when their values change (`restartUnits`), except the timer-driven reaper jobs,
which read the file on every run.

## Layout

Flat by group: the top-level keys are the former Doppler secret names, each a map of
`ENV_KEY: value`:

```yaml
airvpn:
  AIRVPN_PRIVATE_KEY: ...
  AIRVPN_ADDRESSES: ...
notesnook:
  NOTESNOOK_API_SECRET: ...
```

A single value is `sops.secrets."<group>/<KEY>"`; a file that mixes values is
`sops.templates."<name>"` with `config.sops.placeholder."<group>/<KEY>"` (rendered to
`/run/secrets/rendered/<name>`, with the owner/mode its consumer needs). The env variable names
the consumers read are unchanged from the Doppler setup. Env-file values must be single-line and
unquoted; database passwords go into a URL, so they must be URL-safe.

## Host key

A dedicated age key at `/var/lib/sops-nix/key.txt` (not derived from the SSH host key). It is
generated before install and placed by the install procedure: `docs/install.md`. The owner's
recovery key stays offline.

Not in the file: the ZFS tank key (`/etc/zfs/keys/tank.key`, a local root-only file loaded by
`zfs-load-key-tank`) and Tailscale (the owner runs `sudo tailscale up` once).

## group/KEY -> consumer

"(add)" = not in the old cluster, see the list below.

| Group | Keys | Consumer (rendered file) |
|---|---|---|
| `airvpn` | AIRVPN_PRIVATE_KEY, AIRVPN_PRESHARED_KEY, AIRVPN_ADDRESSES; AIRVPN_WG_PUBLIC_KEY, AIRVPN_WG_ENDPOINT | `vpnNamespaces.airvpn` (`airvpn.conf`: qBittorrent, slskd) |
| `qbittorrent-webui` | QBITTORRENT_PASSWORD; QBITTORRENT_WEBUI_PBKDF2 | qBittorrent (`qbittorrent.conf`, owner media), reapers |
| `lidarr-api` | LIDARR_API_KEY | cellarr (`cellarr.env`), `lidarr-downloader.env`, octo (`octo.env`), reapers (`reapers.env`) |
| `cellarr-sidecar` | CELLARR_SIDECAR_KEY | cellarr, cellarr-sidecar (`cellarr*.env`) |
| `reapers` | PROTECTED_TRACKERS | reaper timers (`reapers.env`) |
| `slskd` | SLSKD_USERNAME, SLSKD_PASSWORD (Soulseek login), SLSKD_API_KEY, SLSKD_WEB_USERNAME, SLSKD_WEB_PASSWORD | slskd (`slskd.env`, owner media); octo (SLSKD_WEB_*) |
| `octo` | NAVIDROME_USER, NAVIDROME_PASS, LASTFM_API_KEY; NTFY_URL | octo (`octo.env`) |
| `navidrome-lastfm` | LASTFM_API_KEY, LASTFM_SHARED_SECRET | navidrome (`navidrome.env`) |
| `qui-oidc` | QUI_OIDC_CLIENT_ID, QUI_OIDC_CLIENT_SECRET | qui (`qui.env`) |
| `mam` | MAM_ID | seedboxapi (optional helper, disabled; `seedboxapi.env`) |
| `crowdsec-bouncer-key` | CROWDSEC_BOUNCER_KEY | crowdsec firewall bouncer (secret file, root) |
| `notesnook` | NOTESNOOK_API_SECRET, NOTESNOOK_GARAGE_ACCESS_KEY, _SECRET_KEY, _RPC_SECRET, _ADMIN_TOKEN, SMTP_HOST/PORT/USERNAME/PASSWORD | notesnook sync/identity/sse/monograph (`notesnook-*.env`), garage (`notesnook-garage.toml`) |
| `vaultwarden` | SMTP_HOST/PORT/USERNAME/PASSWORD/FROM, BITWARDEN_INSTALLATION_ID/KEY; VAULTWARDEN_DB_PASSWORD, VAULTWARDEN_SSO_CLIENT_ID, VAULTWARDEN_SSO_CLIENT_SECRET, VAULTWARDEN_ADMIN_TOKEN | vaultwarden (`vaultwarden.env`); VAULTWARDEN_DB_PASSWORD also sets the postgres role (secret file, owner postgres) |
| `rauthy` (add, only while `homelab.rauthy.enable`) | ENC_KEYS, ENC_KEY_ACTIVE, HQL_SECRET_RAFT, HQL_SECRET_API, BOOTSTRAP_ADMIN_EMAIL, BOOTSTRAP_ADMIN_PASSWORD, FILES_CLIENT_SECRET (SMTP reuses `vaultwarden/SMTP_*`) | Rauthy (`rauthy.env`, `rauthy-clients.json`), docs/authentik-replacement.md section 8 |
| `authentik` | SMTP_HOST/PORT/USERNAME/PASSWORD/FROM; AUTHENTIK_SECRET_KEY, AUTHENTIK_DB_PASSWORD | authentik server + worker (`authentik.env`); AUTHENTIK_DB_PASSWORD also sets the postgres role |
| `immich-config`, `immich-api` | IMMICH_CONFIG_JSON, IMMICH_API_KEY | Immich OAuth client secret (extracted from the JSON at start, `immich.nix`); the API key is read by `scripts/smoke-test.sh` |
| `files` | FILES_OIDC_CLIENT_SECRET | SFTPGo OIDC, only when wired (`files.nix`) |

## Keys added after the export (2026-12-09)

Copied from the old cluster's plain configuration into sops on the server, never printed:
`airvpn/AIRVPN_WG_PUBLIC_KEY` and `AIRVPN_WG_ENDPOINT` (gluetun's server list, server Aquila,
port 1637), `qbittorrent-webui/QBITTORRENT_WEBUI_PBKDF2` (old qBittorrent.conf),
`reapers/PROTECTED_TRACKERS` (old reaper CronJobs), `octo/NTFY_URL` (old Octo env),
`slskd/SLSKD_WEB_USERNAME` and `SLSKD_WEB_PASSWORD` (Octo's old slskd login).
`slskd/SLSKD_USERNAME`/`SLSKD_PASSWORD` are the Soulseek network login.

`github/UPSTREAM_ISSUE_TOKEN` (NOT in the file yet; the owner adds it): a fine-grained GitHub personal access token with
only "Issues: read and write" on public repositories (no other scope, short expiry is fine). Used by the dashboard's
Post button and by leakwatch's automatic report (`docs/leakwatch.md`). Add it with `sops secrets/secrets.yaml`
(`github:` / `UPSTREAM_ISSUE_TOKEN: ...`), then set `homelab.leakwatch.tokenSecret = true` and push. Never set the option
before the key exists: a declared key that is missing from the file breaks activation. Without it leaks are still detected,
diagnosed and drafted; the card offers copyable text.

Still to add when wired: `files/FILES_OIDC_CLIENT_SECRET` (SFTPGo OIDC, optional).
