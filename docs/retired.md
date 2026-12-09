# Retired services (not ported)

These ran on the previous k3s/Arch host. Owner decision 2026-12-09: they are retired,
not migrated to the NixOS rebuild. Their data may remain on `tank` until trimmed.

- Nextcloud (replaced by SFTPGo WebDAV, modules/apps/files.nix)
- Forgejo
- MinIO (CNPG WAL archive / restic repo target of the old cluster)
- Pelican / wings game-server stack, pumpkin-games
- Bitmagnet
- Readarr, Prowlarr
- Invidious, Funkwhale, Memos, Blinko, PeerTube, AIOStreams
- nyc-transit
- spatial-sidecar and the spatial audio library (retired entirely)
- k3s itself, metallb, nfs-csi, in-cluster Prometheus
- Pangolin and other compose projects under /opt (never running)
