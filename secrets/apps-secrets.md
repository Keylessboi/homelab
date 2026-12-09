# App secrets (names only, no values)

All live in secrets/secrets.yaml (sops, created by the owner). Owner/mode are the
sops-nix settings. "env" = systemd/podman EnvironmentFile format (KEY=value lines).

| Secret name | Consumer | Format | Owner / mode |
|---|---|---|---|
| postgres/vaultwarden-password | postgresql-passwords.service | raw text, one line | postgres 0400 |
| postgres/authentik-password | postgresql-passwords.service | raw text, one line | postgres 0400 |
| vaultwarden/env | vaultwarden container | env: DATABASE_URL (password = postgres/vaultwarden-password), SSO_CLIENT_ID, SSO_CLIENT_SECRET, SMTP_HOST/PORT/USERNAME/PASSWORD/FROM, PUSH_INSTALLATION_ID/KEY, admin-page setting as before (ADMIN_TOKEN or DISABLE_ADMIN_TOKEN) | root 0400 |
| authentik/env | authentik server + worker | env: AUTHENTIK_SECRET_KEY (same as old cluster), AUTHENTIK_POSTGRESQL__PASSWORD (= postgres/authentik-password), AUTHENTIK_EMAIL__HOST/PORT/USERNAME/PASSWORD/FROM/USE_TLS/USE_SSL/TIMEOUT | root 0400 |
| files/oidc-client-secret | SFTPGo OIDC (TODO, not yet wired) | raw text | root 0400 (change to sftpgo when wired) |
| notesnook/sync.env | notesnook-sync | env (API secret, Mongo connection string, S3/Garage keys, SMTP_*) | root 0400 |
| notesnook/identity.env | notesnook-identity | env (Mongo connection string, API secret) | root 0400 |
| notesnook/sse.env | notesnook-sse | env | root 0400 |
| notesnook/monograph.env | notesnook-monograph | env | root 0400 |
| notesnook/garage.toml | garage container (mounted as /etc/garage.toml) | TOML incl. rpc_secret, admin tokens | root 0400 |
| vpn/airvpn-wg.conf | VPN-Confinement namespace airvpn | wg-quick config file | root 0400 |
| qbittorrent/webui-pbkdf2 | qBittorrent (sops template qbittorrent.conf) | text `@ByteArray(salt:hash)`, no quotes | media 0400 |
| slskd/env | slskd | env: SLSKD_SLSK_USERNAME, SLSKD_SLSK_PASSWORD, SLSKD_USERNAME, SLSKD_PASSWORD, optional SLSKD_API_KEY | root 0400 |
| navidrome/env | navidrome | env: ND_LASTFM_APIKEY, ND_LASTFM_SECRET | root 0400 |
| cellarr/env | cellarr | env: CELLARR_API__API_KEY (the old Lidarr API key), CELLARR_PLUGINS__DOTNET_SIDECAR_KEY | root 0400 |
| cellarr/sidecar.env | cellarr-sidecar | env: LIDARR__AUTH__APIKEY (same value as CELLARR_PLUGINS__DOTNET_SIDECAR_KEY) | root 0400 |
| lidarr-downloader/env | lidarr-downloader | env: LIDARR_API_KEY (the cellarr API key) | root 0400 |
| octo/env | octo | env: Subsonic__AdminUsername, Subsonic__AdminPassword, Soulseek__Username, Soulseek__Password, Lidarr__ApiKey (cellarr API key), LastFm__ApiKey, Notifications__NtfyUrl | root 0400 |
| qui/env | qui | env: QUI__OIDC_CLIENT_ID, QUI__OIDC_CLIENT_SECRET | root 0400 |
| music/reapers.env | seed-reaper, qbit-* reapers, lidarr-slskd-stale-reaper timers | env: QBIT_USER, QBIT_PASS (the qBittorrent WebUI login), LIDARR_API_KEY (cellarr API key), PROTECTED_TRACKERS (comma separated private-tracker domains) | root 0400 |
| crowdsec/firewall-bouncer-key | crowdsec-firewall-bouncer (+ registration unit) | raw text, one line: any random key (e.g. `openssl rand -hex 32`) | root 0400 |
| seedboxapi/env, socks5/env | optional helpers (disabled by default) | env | root 0400 |
| applemusic-wrapper/env, applemusic-decryptor/env | Apple Music helpers (optional, disabled by default) | env | root 0400 |

Values come from the old cluster's Kubernetes Secrets (same values, so existing sessions/API
clients keep working): the Lidarr API key is the cellarr API key; AUTHENTIK_SECRET_KEY must be
identical to the old one or the restored Authentik database cannot be decrypted.

Secrets of the optional helpers are declared only when the matching
`homelab.music.custom.<name>.enable = true`.
Immich needs no secret (peer auth over the unix socket); add `immich/env` later for OIDC.
