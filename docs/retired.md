# Retired services (not ported)

These ran on the previous k3s/Arch host. Owner decision 2026-12-09: they are retired,
not migrated to the NixOS rebuild. Their data may remain on `tank` until trimmed.

- Nextcloud (replaced by SFTPGo WebDAV, modules/apps/files.nix)
- Forgejo
- MinIO (CNPG WAL archive / restic repo target of the old cluster)
- Pelican / wings game-server stack, pumpkin-games
- Bitmagnet
- Readarr (retired for good). Prowlarr was retired with the cluster but is back since 2026-12-13 as a VPN-confined,
  UI-on-demand service with no public hostname (`docs/prowlarr.md`); its old hostname and Authentik outpost ingress stay gone
- Invidious, Funkwhale, Memos, Blinko, PeerTube, AIOStreams
- nyc-transit
- spatial-sidecar and the spatial audio library (retired entirely)
- k3s itself, metallb, nfs-csi, in-cluster Prometheus
- Pangolin and other compose projects under /opt (never running)
- Lidarr itself (replaced by cellarr, modules/apps/music/cellarr.nix; the plain `lidarr`
  deployment was already scaled to 0, native `services.lidarr` module deleted)
- cellarr-rehearsal, lidarr-downloader-rehearsal and the cellarr-shadow-diff / -fresh / -full
  cronjobs (test rig for the cellarr cutover; nothing in cellarr-shadow depends on them)
- gluetun, the in-pod HTTP proxy and the Nextcloud upload hook of the old qBittorrent pod
  (replaced by the VPN-Confinement namespace; Nextcloud is retired; nextcloud-upload-sweep,
  games-mount-scan)
- Traefik middlewares: crowdsec bouncer and rate-limit are reproduced by `modules/apps/security.nix`
  (nftables bouncer, caddy-ratelimit), forward auth and strip-auth-headers by `lib.nix`; the unused
  `rate-limit-auth` and `lan-only` middlewares are not.
- Cluster maintenance cronjobs without a port yet (inline scripts, not part of the five
  reaper jobs): lidarr-maintenance (downloads a script from GitHub at run time),
  lidarr-search-sniper, recycle-bin-prune, beets-import (suspended), restore-drill,
  backup-freshness, pgdump-backup, vaultwarden-data-backup (replaced by the native
  postgresqlBackup timers and ZFS snapshots).
- Ported as OPTIONAL, disabled containers because their images are local builds or the config
  is unknown: applemusic-wrapper, applemusic-decryptor, seedboxapi, socks5
  (homelab.music.custom.*).
