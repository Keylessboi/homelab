# App secrets (names only, no values)

All live in secrets/secrets.yaml (sops, created by the owner). Owner/mode are the
sops-nix settings. "env" = systemd/podman EnvironmentFile format (KEY=value lines).

| Secret name | Consumer | Format | Owner / mode |
|---|---|---|---|
| postgres/vaultwarden-password | postgresql-passwords.service | raw text, one line | postgres 0400 |
| postgres/authentik-password | postgresql-passwords.service | raw text, one line | postgres 0400 |
| vaultwarden/env | vaultwarden container | env: DATABASE_URL (password = postgres/vaultwarden-password), ADMIN_TOKEN, SSO_CLIENT_SECRET | root 0400 |
| authentik/env | authentik server + worker | env: AUTHENTIK_SECRET_KEY, AUTHENTIK_POSTGRESQL__PASSWORD (= postgres/authentik-password), optional AUTHENTIK_EMAIL__* | root 0400 |
| files/oidc-client-secret | SFTPGo OIDC (TODO, not yet wired) | raw text | root 0400 (change to sftpgo when wired) |
| notesnook/sync.env | notesnook-sync | env (API secret, Mongo connection string, S3/Garage keys, SMTP_*) | root 0400 |
| notesnook/identity.env | notesnook-identity | env (Mongo connection string, API secret) | root 0400 |
| notesnook/sse.env | notesnook-sse | env | root 0400 |
| notesnook/monograph.env | notesnook-monograph | env | root 0400 |
| notesnook/garage.toml | garage container (mounted as /etc/garage.toml) | TOML incl. rpc_secret, admin tokens | root 0400 |
| vpn/airvpn-wg.conf | VPN-Confinement namespace airvpn | wg-quick config file | root 0400 |
| qbittorrent/webui-pbkdf2 | qBittorrent (sops template qbittorrent.conf) | text `@ByteArray(salt:hash)`, no quotes | media 0400 |
| slskd/env | slskd | env: SLSKD_SLSK_USERNAME, SLSKD_SLSK_PASSWORD, SLSKD_USERNAME, SLSKD_PASSWORD, optional SLSKD_API_KEY | root 0400 |
| lidarr/env | lidarr | env: LIDARR__AUTH__APIKEY | root 0400 |
| navidrome/env | navidrome | env: ND_LASTFM_APIKEY, ND_LASTFM_SECRET (optional) | root 0400 |
| octo/env | octo (optional, disabled by default) | env | root 0400 |
| lidarr-downloader/env | lidarr-downloader (optional) | env | root 0400 |
| cellarr/env | cellarr (optional) | env | root 0400 |
| seedboxapi/env | seedboxapi (optional; MAM session) | env | root 0400 |
| socks5/env | socks5 proxy (optional) | env | root 0400 |
| applemusic-wrapper/env, applemusic-decryptor/env | Apple Music helpers (optional) | env | root 0400 |

Optional-container secrets are declared only when the matching
`homelab.music.custom.<name>.enable = true`.
Immich needs no secret (peer auth over the unix socket); add `immich/env` later for OIDC.
