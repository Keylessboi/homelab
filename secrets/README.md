# Secrets

Secrets come from Doppler (project `kubernetes`, config `prd`), the same source the old k3s
cluster synced with the Doppler operator. Nothing secret is in this repo or the Nix store;
only key NAMES appear here. The mechanism is `modules/base/doppler.nix`.

## How the token gets onto the host

1. In Doppler, the owner creates a read-only service token for project `kubernetes`,
   config `prd` (Project > prd > Access > Service Tokens, access: Read).
2. The owner writes it on the host, as root, never via the repo or a command line that is logged:
   ```
   sudo install -d -m 0700 /etc/doppler
   sudo sh -c 'umask 077; cat > /etc/doppler/token'    # paste the token, Ctrl-D
   sudo chmod 0400 /etc/doppler/token
   ```
3. `sudo systemctl start doppler-secrets` (it also runs at every boot). It reads the token into
   the `DOPPLER_TOKEN` environment variable (not argv, not logged), downloads the config and
   renders each declared secret to `/run/secrets/<name>` with its owner and mode.
   Check: `systemctl status doppler-secrets`, `ls -l /run/secrets`.

Offline boot: every successful fetch refreshes Doppler's encrypted fallback file
`/var/lib/doppler/fallback.json`; if Doppler is unreachable the fallback is used. The first boot
after install therefore needs internet once. The token file must be restored (or re-created)
after a reinstall; keep the token in the password manager.

Refresh: `doppler-secrets-refresh.timer` re-renders the files every 15 minutes. It restarts
NOTHING: a service picks up a rotated value only when it is restarted
(`systemctl restart podman-<app>`). A service that needs a secret has `After=`/`Requires=` on
`doppler-secrets.service` (`homelab.doppler.consumers`).

Not from Doppler (boot must not depend on the internet):
- ZFS tank key: root-only local file `/etc/zfs/keys/tank.key` (0400), restored by the owner from
  the offline copy; loaded by `zfs-load-key-tank`.
- Tailscale: the owner runs `sudo tailscale up` once after first boot (no auth key in the config).

## Declaring a secret

```nix
homelab.doppler.secrets."app.env" = {
  keys = [ "SOME_DOPPLER_KEY" ];
  rename.SOME_DOPPLER_KEY = "ENV_NAME";        # optional
  compose.DATABASE_URL = "postgresql://u:{{DB_PASSWORD}}@127.0.0.1/db";  # optional
  # format = "file" (raw single value) | "template" (template = "... {{KEY}} ...")
  owner = "root"; group = "root"; mode = "0400";
};
homelab.doppler.consumers = [ "podman-app" ];
# path: config.homelab.doppler.secrets."app.env".path  (= /run/secrets/app.env)
```
Env-format values must be single-line and unquoted. Postgres role passwords are embedded in a
URL, so use URL-safe values (`openssl rand -hex 24`).

## Secrets, Doppler keys and consumers

"existing" keys are synced to the cluster today; "ADD" keys do not exist yet and must be created
in Doppler before the consumer can start (see the next section).

| /run/secrets/ name | Doppler keys | Consumer |
|---|---|---|
| `airvpn.conf` (template) | AIRVPN_PRIVATE_KEY, AIRVPN_PRESHARED_KEY, AIRVPN_ADDRESSES (existing); AIRVPN_WG_PUBLIC_KEY, AIRVPN_WG_ENDPOINT (ADD) | `vpnNamespaces.airvpn` (qBittorrent, slskd) |
| `qbittorrent.conf` (template, media) | QBITTORRENT_WEBUI_PBKDF2 (ADD) | qBittorrent |
| `reapers.env` | QBITTORRENT_PASSWORD, LIDARR_API_KEY (existing); PROTECTED_TRACKERS (ADD) | reaper timers |
| `slskd.env` | SLSKD_USERNAME, SLSKD_PASSWORD, SLSKD_API_KEY (existing); SOULSEEK_USERNAME, SOULSEEK_PASSWORD (ADD) | slskd |
| `navidrome.env` | LASTFM_API_KEY, LASTFM_SHARED_SECRET | navidrome |
| `octo.env` | NAVIDROME_USER, NAVIDROME_PASS, SLSKD_USERNAME, SLSKD_PASSWORD, LIDARR_API_KEY, LASTFM_API_KEY (existing); NTFY_URL (ADD) | octo |
| `qui.env` | QUI_OIDC_CLIENT_ID, QUI_OIDC_CLIENT_SECRET | qui |
| `cellarr.env`, `cellarr-sidecar.env` | LIDARR_API_KEY (existing); CELLARR_SIDECAR_KEY (ADD) | cellarr, sidecar |
| `lidarr-downloader.env` | LIDARR_API_KEY | lidarr-downloader |
| `postgres-vaultwarden-password` (postgres) | VAULTWARDEN_DB_PASSWORD (ADD) | postgresql-passwords |
| `postgres-authentik-password` (postgres) | AUTHENTIK_DB_PASSWORD (ADD) | postgresql-passwords |
| `vaultwarden.env` | SMTP_HOST/PORT/USERNAME/PASSWORD/FROM, BITWARDEN_INSTALLATION_ID/KEY (existing); VAULTWARDEN_DB_PASSWORD, VAULTWARDEN_SSO_CLIENT_ID, VAULTWARDEN_SSO_CLIENT_SECRET, VAULTWARDEN_ADMIN_TOKEN (ADD) | vaultwarden |
| `authentik.env` | SMTP_HOST/PORT/USERNAME/PASSWORD/FROM (existing); AUTHENTIK_SECRET_KEY, AUTHENTIK_DB_PASSWORD (ADD) | authentik server, worker |
| `crowdsec-bouncer-key` | CROWDSEC_BOUNCER_KEY (existing) | crowdsec firewall bouncer |
| `notesnook-sync.env`, `-identity.env`, `-sse.env`, `-monograph.env`, `notesnook-garage.toml` | NOTESNOOK_API_SECRET, NOTESNOOK_GARAGE_ACCESS_KEY/SECRET_KEY/RPC_SECRET/ADMIN_TOKEN, SMTP_* (existing) | notesnook containers, garage |
| `seedboxapi.env` etc. (optional helpers, disabled) | MAM_ID (existing) | `homelab.music.custom.*` |

## To add in Doppler (project kubernetes, config prd)

Keys with no equivalent in the current DopplerSecret list. Copy the value from the old cluster
Secret where one exists, otherwise generate it.

- AIRVPN_WG_PUBLIC_KEY, AIRVPN_WG_ENDPOINT (AirVPN server public key and `host:port`)
- QBITTORRENT_WEBUI_PBKDF2 (the old `WebUI\Password_PBKDF2` value, `@ByteArray(salt:hash)`)
- PROTECTED_TRACKERS, NTFY_URL
- SOULSEEK_USERNAME, SOULSEEK_PASSWORD
- CELLARR_SIDECAR_KEY (random; old cellarr sidecar key if known)
- VAULTWARDEN_DB_PASSWORD, AUTHENTIK_DB_PASSWORD (new, URL-safe random: the native Postgres roles)
- VAULTWARDEN_SSO_CLIENT_ID, VAULTWARDEN_SSO_CLIENT_SECRET, VAULTWARDEN_ADMIN_TOKEN (old values;
  if there was no admin token, drop it from `vaultwarden.nix` and set DISABLE_ADMIN_TOKEN)
- AUTHENTIK_SECRET_KEY (MUST equal the old cluster's value or the restored database is unreadable)
- FILES_OIDC_CLIENT_SECRET (SFTPGo OIDC client secret; only when OIDC is wired, `files.nix`)
- TAILSCALE_AUTH_KEY: optional, only if you want unattended `tailscale up` (not wired)

The Doppler keys marked existing must still be present in `kubernetes/prd`; keys that only live in
a cluster Secret (e.g. an Authentik or Vaultwarden value never put in Doppler) belong in the ADD list.
