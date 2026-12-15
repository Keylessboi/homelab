# Job: finish the Mornye + Octo music cutover (owner request 2026-12-15)

RESUMING: this job may be a retry after a usage limit or crash. Work in your own clone
(`git clone https://github.com/Keylessboi/homelab ~/hl-mornye-octo`, or pull it), never in
`/etc/nixos/homelab`. Read `/etc/nixos/homelab/AGENTS.md` and `CLAUDE.md` first and follow
every Safety and maintenance-window rule. No secrets, private IPs, serials, content names
or torrent names in commits, docs, prompts or output.

Owner decisions (2026-12-15):
- Keep `slskd` (and the `slskr` trial) inside the `airvpn` namespace; P2P must never leave
  the VPN and the slskd -> slskr replacement is separate work.
- Replace the legacy acquisition stack with Octo + Mornye: retire qBittorrent/qui,
  Prowlarr, FlareSolverr, cellarr (+ sidecar), lidarr-downloader, beets and (after the Octo
  library move) Navidrome. Keep `music-opus-convert`, `soulseek-cleanup`, Octo + its
  yt-dlp-shim/bgutil companions and optional octo-sonic.
- MASTER branch merge must be safe: this PR only wires Mornye into Octo and keeps the old
  stack running. Verify first, then retire old services one at a time in the maintenance
  window.

Steps:
1. Prerequisite: the sops secret `mornye/WEB_TOKEN` must exist in `secrets/secrets.yaml`
   (group `mornye`; a long random value; never print it). If it is missing, do NOT deploy
   and do not bypass sops: file a decision/complaint for the owner and stop this attempt.
2. After the PR is deployed, check `podman-mornye` starts with its read-only root and the
   shared podman network, `/srv/apps/mornye/data` is writable by media, and no host/public
   port is published. Install the reviewed Mornye extensions from the local built packages
   into `/srv/apps/mornye/data/extensions/<name>/` (manifest.json + runtime files) or use
   a configured registry; verify the lossless-first / MP3-last service order.
3. Test Octo -> Mornye on a short song (heart it through a test client), confirm Octo
   validates and files the result, and check `music-opus-convert` still keeps the library
   Opus VBR 192. If Octo rejects a lossless source converted to Opus by a Mornye
   extension, adjust the extension to hand Octo lossless and rely on the converter; open
   a PR instead of hot-editing the data directory if code changes are needed.
4. Verify `docs/mornye.md`, `octo.nix` and the Octo dashboard (Mornye enabled, Lidarr
   source removed, Soulseek kept, placement AfterSoulseek, services order) and run
   `scripts/smoke-test.sh`.
5. When the trial succeeds, in the maintenance window move the library server to Octo
   (`Move to Octo`, importing the Navidrome DB from `/srv/apps/navidrome/data`; verify
   users, playlists, stars, plays and shares before deleting/changing Navidrome), retarget
   `music-opus-convert` rescan from cellarr to Octo/Navidrome, and remove the retired
   modules/Caddy sites/firewall/sops references in small tested commits. Update dashboard
   categories, `security.nix`, `net.nix`, smoke test, docs and a `docs/doctor.md` entry.
   Never remove ZFS datasets or app state directories in this job.
6. Finish with a short report: what was verified, what was retired, memory savings, open
   items and any owner decisions needed. Push only after CI passes.
