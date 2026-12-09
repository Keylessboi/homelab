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
| `airvpn` | AIRVPN_PRIVATE_KEY, AIRVPN_PRESHARED_KEY, AIRVPN_ADDRESSES; AIRVPN_WG_PUBLIC_KEY, AIRVPN_WG_ENDPOINT (add) | `vpnNamespaces.airvpn` (`airvpn.conf`: qBittorrent, slskd) |
| `qbittorrent-webui` | QBITTORRENT_PASSWORD; QBITTORRENT_WEBUI_PBKDF2 (add) | qBittorrent (`qbittorrent.conf`, owner media), reapers |
| `lidarr-api` | LIDARR_API_KEY | cellarr (`cellarr.env`), `lidarr-downloader.env`, octo (`octo.env`), reapers (`reapers.env`) |
| `cellarr-sidecar` | CELLARR_SIDECAR_KEY (add) | cellarr, cellarr-sidecar (`cellarr*.env`) |
| `reapers` | PROTECTED_TRACKERS (add) | reaper timers (`reapers.env`) |
| `slskd` | SLSKD_USERNAME, SLSKD_PASSWORD, SLSKD_API_KEY; SOULSEEK_USERNAME, SOULSEEK_PASSWORD (add) | slskd (`slskd.env`, owner media); octo (SLSKD_USERNAME/PASSWORD) |
| `octo` | NAVIDROME_USER, NAVIDROME_PASS, LASTFM_API_KEY; NTFY_URL (add) | octo (`octo.env`) |
| `navidrome-lastfm` | LASTFM_API_KEY, LASTFM_SHARED_SECRET | navidrome (`navidrome.env`) |
| `qui-oidc` | QUI_OIDC_CLIENT_ID, QUI_OIDC_CLIENT_SECRET | qui (`qui.env`) |
| `mam` | MAM_ID | seedboxapi (optional helper, disabled; `seedboxapi.env`) |
| `crowdsec-bouncer-key` | CROWDSEC_BOUNCER_KEY | crowdsec firewall bouncer (secret file, root) |
| `notesnook` | NOTESNOOK_API_SECRET, NOTESNOOK_GARAGE_ACCESS_KEY, _SECRET_KEY, _RPC_SECRET, _ADMIN_TOKEN, SMTP_HOST/PORT/USERNAME/PASSWORD | notesnook sync/identity/sse/monograph (`notesnook-*.env`), garage (`notesnook-garage.toml`) |
| `vaultwarden` | SMTP_HOST/PORT/USERNAME/PASSWORD/FROM, BITWARDEN_INSTALLATION_ID/KEY; VAULTWARDEN_DB_PASSWORD, VAULTWARDEN_SSO_CLIENT_ID, VAULTWARDEN_SSO_CLIENT_SECRET, VAULTWARDEN_ADMIN_TOKEN (add) | vaultwarden (`vaultwarden.env`); VAULTWARDEN_DB_PASSWORD also sets the postgres role (secret file, owner postgres) |
| `authentik` | SMTP_HOST/PORT/USERNAME/PASSWORD/FROM; AUTHENTIK_SECRET_KEY, AUTHENTIK_DB_PASSWORD (add) | authentik server + worker (`authentik.env`); AUTHENTIK_DB_PASSWORD also sets the postgres role |
| `immich-config`, `immich-api` | IMMICH_CONFIG_JSON, IMMICH_API_KEY | none yet (exported for the later Immich config step) |
| `files` | FILES_OIDC_CLIENT_SECRET (add) | SFTPGo OIDC, only when wired (`files.nix`) |

## Keys not present in the export, to add with `sops secrets/secrets.yaml`

Copy the value from the old cluster/host where one exists, otherwise generate it.

- `airvpn`: AIRVPN_WG_PUBLIC_KEY, AIRVPN_WG_ENDPOINT (AirVPN server public key and `host:port`)
- `qbittorrent-webui`: QBITTORRENT_WEBUI_PBKDF2 (the old `WebUI\Password_PBKDF2` value, `@ByteArray(salt:hash)`)
- `reapers`: PROTECTED_TRACKERS (comma separated tracker domains)
- `octo`: NTFY_URL
- `slskd`: SOULSEEK_USERNAME, SOULSEEK_PASSWORD
- `cellarr-sidecar`: CELLARR_SIDECAR_KEY (random; the old cluster has `lidarr/cellarr-sidecar`, verify it is the live one)
- `vaultwarden`: VAULTWARDEN_DB_PASSWORD (old CNPG role password, URL-safe), VAULTWARDEN_SSO_CLIENT_ID,
  VAULTWARDEN_SSO_CLIENT_SECRET, VAULTWARDEN_ADMIN_TOKEN (old values; if there was no admin token,
  drop it from `vaultwarden.nix` and set DISABLE_ADMIN_TOKEN)
- `authentik`: AUTHENTIK_DB_PASSWORD (old CNPG role password), AUTHENTIK_SECRET_KEY (MUST equal the old
  cluster's value or the restored database is unreadable)
- `files`: FILES_OIDC_CLIENT_SECRET (SFTPGo OIDC client secret; only when OIDC is wired)

Several of these (the Vaultwarden/Authentik values and CELLARR_SIDECAR_KEY) do exist as
Kubernetes Secrets; the export script reads them via `private/secrets-export-map.json`. Every
key in the table above must exist in `secrets/secrets.yaml` or the unit that renders its template
fails at activation with the missing key's name.
