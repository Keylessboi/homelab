# homelab

NixOS configuration for **awesomemediaserver**, the home production server.
k3s is retired: every app runs as a native NixOS service or a podman container,
declared in this flake. Secrets live in `secrets/secrets.yaml`, encrypted with sops.

## At a glance

| What | Where |
|---|---|
| Host | awesomemediaserver, LAN `192.168.1.67` and `192.168.1.240` (static, systemd-networkd) |
| OS disk | NVMe: `/boot` (vfat), L2ARC partition for `tank`, and LUKS `cryptroot` (unlocked by the TPM) holding ZFS pool `rpool`; see `hosts/awesomemediaserver/disko.nix` |
| Data pool | `tank`: encrypted ZFS on the HDDs, mounted at `/tank`; key at `/etc/zfs/keys/tank.key` |
| Reverse proxy | Caddy, with CrowdSec and per-host rate limits (`modules/apps/security.nix`) |
| Secrets | sops-nix; host age key at `/var/lib/sops-nix/key.txt` |
| Remote unlock | If the TPM refuses, SSH to the initrd: `ssh -p 2222 root@192.168.1.67`, then `systemd-tty-ask-password-agent --query` |

## Current state (2026-12-10)

- Cut over from k3s on 2026-12-09/10. All apps restored and tested (`docs/testing.md` has the results log).
- **Music migration in progress.** The 3 TB library is still being copied from the old pool
  (`music-migration-rsync`; progress in `/root/music-rsync.log`). Until it finishes, the old
  library is served read-only through an overlay, and cellarr, beets, the downloaders and
  the reapers are held off (Octo runs, saving downloads to the new pool) (`homelab.music.migration.active = true`). The cutover steps are in
  `docs/music-cutover.md`; after that the old disk becomes a mirror of `tank`.
- Open follow-ups: `docs/backlog.md`.

## Apps (all on `*.sandstorm.chat`)

| App | Host | Module |
|---|---|---|
| Authentik (SSO) | `authentik.` | `modules/apps/authentik.nix` |
| Vaultwarden | `vaultwarden.` | `modules/apps/vaultwarden.nix` |
| Immich | `immich.` | `modules/apps/immich.nix` |
| Notesnook (sync server) | `notesnook-{api,auth,events,mono,files}.` | `modules/apps/notesnook.nix` |
| SFTPGo / WebDAV (replaces Nextcloud) | `files.` | `modules/apps/files.nix` |
| Navidrome | `navidrome.` | `modules/apps/music/navidrome.nix` |
| cellarr (music manager) | `lidarr.` | `modules/apps/music/cellarr.nix` |
| Octo + octo-sonic | `octo.` | `modules/apps/music/octo.nix` |
| Dashboard + complaint form (admins only) | `dash.` | `modules/apps/dashboard.nix` |
| Log watcher + Claude auto-fix (journald -> dashboard issues, ntfy) | timer, no web UI | `modules/base/log-watcher.nix` |
| Memory-leak watch: sampler, detector, agent diagnosis, redacted upstream report (dashboard card) | timer, `dash.` card | `modules/base/leakwatch.nix` |
| Game streaming (Wolf + Steam, Moonlight on the LAN, gaming only) | LAN ports only, no web UI | `modules/apps/gaming.nix` |
| qui (qBittorrent UI) | `qui.` | `modules/apps/music/qui.nix` |
| qBittorrent, slskd | VPN namespace only (AirVPN WireGuard, kill switch) | `modules/apps/music/{qbittorrent,slskd,vpn}.nix` |
| beets, FlareSolverr, yt-dlp shim + bgutil | internal | `modules/apps/music/` |

Shared Postgres (Immich, Vaultwarden, Authentik): `modules/apps/postgres.nix`.
Retention rules: Soulseek downloads are deleted after import; music torrents are
removed 14 days after import (`modules/apps/music/{reapers,retention}.nix`).
Retired apps and why are listed in `docs/retired.md`.

## Day-to-day

```bash
# apply a change (on the server, from a checkout of this repo)
sudo nixos-rebuild switch --flake path:.#awesomemediaserver

# health check of everything (writes a report to /root/smoke-test-<date>.md)
sudo scripts/smoke-test.sh --report
sudo scripts/smoke-test.sh --only vpn --vpn-killswitch

# edit a secret
sops secrets/secrets.yaml
```

CI (`.github/workflows/check.yml`) evaluates both flake configurations and builds Caddy on every push.

## Docs

- `docs/install.md`: fresh install and the headless (nixos-anywhere) path
- `docs/storage.md`: pools, datasets, hot/bulk placement, L2ARC
- `docs/gaming.md`: game streaming (Wolf, Moonlight pairing, Steam, adding games, gaming mode)
- `docs/migration-data-map.md`: where each app's data came from in the k3s era
- `docs/testing.md`: the automated and manual test checklist
- `docs/gpu.md`: what runs on the GPU (VA-API encode, Steam), what cannot, and why
- `docs/music-opus.md`: the library is Opus VBR 192 in its own dataset; conversion pipeline and rules
- `docs/log-watcher.md`: journald log watcher, issues, automatic Claude diagnosis and fix
- `docs/leakwatch.md`: memory-leak detection, diagnosis down to the upstream code, redacted upstream reports
- `docs/backlog.md`: known follow-ups
- `AGENTS.md` (imported by `CLAUDE.md`): instructions for the agent running on the server (health reviews and fixes); `docs/agent.md`: swapping the agent backend
- `scripts/restore-after-install.sh`: the restore run used for the 2026-12-10 cutover
