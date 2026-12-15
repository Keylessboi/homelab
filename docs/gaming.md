# Game streaming ("GeForce Now at home")

Play PC games from a Chromebook (or any Moonlight client) on the server's GPU. Module:
`modules/apps/gaming.nix` (+ `modules/apps/gaming/`). It is for gaming only: the one app Wolf
offers is Steam. There is no desktop, no browser and no other app, nothing of the host is
mounted into the session besides the games dataset and the session's own state, and it is not a
remote-access path for anything else.

## Architecture

```
Moonlight (Chromebook) --LAN/tailscale--> Wolf (podman container "wolf", host network, root)
                                            |  Docker-compatible API on /run/podman/podman.sock
                                            v
                                          WolfSteam_<client> (per-session container: Steam + Proton + sway,
                                          runs as uid/gid 1500 "gamer", 12 GiB RAM cap)
Wolf encodes with VA-API (radeonsi, AMD VCN) H.264/HEVC, zero-copy from the virtual compositor.
```

- **Wolf** (games-on-whales/wolf, `stable`, pinned by digest in `gaming.nix`) speaks the
  Moonlight/GameStream protocol. Tested here: starts, finds the RX 5500 XT, picks the VA-API
  H.264 and HEVC encoders ("zero copy pipeline on AMD"), listens on the Moonlight ports, creates
  the Steam session container through podman's Docker API socket and Steam starts in it.
  **Podman works** with Wolf (documented upstream as a rootful Quadlet setup; we use
  `oci-containers` instead). Two podman/Docker differences were found and handled:
  podman creates the parents of nested bind mounts as root (fixed by a cont-init script that
  hands `~/.local/share/Steam` to the game user), and Wolf's own `/run/udev` mount must not be
  repeated in the app config.
- **Codecs**: H.264 and HEVC via VA-API only. Software encoders and AV1 are removed from the
  pipeline list on purpose (`modules/apps/gaming/wolf-gstreamer.toml`): the RX 5500 XT cannot
  encode AV1, and a silent CPU fallback would take the server down for the other apps. If the
  GPU encoder fails, Wolf fails loudly.
- **Identity**: user/group `gamer` (uid/gid 1500), not `media`: a game cannot touch music or
  photos. Wolf runs sessions as that uid (`WOLF_DEFAULT_RUN_UID`).
- **Config**: `/srv/apps/wolf/cfg/config.toml` is rendered at every start from the repo
  (profile, Steam app, image digests, encoder list). Pairings and the host uuid are read from the
  old file and kept (`wolf-render-config.py`), so a redeploy never un-pairs the Chromebook.
  Do not edit that file by hand; edit `gaming.nix`.

### Security notes (what Wolf strictly needs)

- Wolf gets the podman socket: that is root-equivalent control of the container engine. It is
  the price of the Docker-API design (the alternative, Sunshine on the host, would run a
  network-facing service as a login-session user with direct GPU and input access, no
  isolation of Steam from the host at all). Mitigations: only this container has the socket,
  `no-new-privileges`, memory cap, the Wolf API socket is `/run/wolf` mode 0750 root,
  Moonlight pairing needs a PIN the owner types, and the ports are LAN-only.
- Wolf container: `/dev` is bind-mounted and `/run/udev` shared (virtual gamepads are created at
  runtime); the device cgroup still limits what it can open to `/dev/dri`, uinput, uhid and
  the input character major 13.
- Steam session container: `seccomp=unconfined`, `SYS_ADMIN`/`SYS_NICE`/`SYS_PTRACE` (Steam's
  sandbox and Proton need them, same as upstream), not privileged, own network namespace on the
  default podman bridge (it can reach the same few host ports every container can: 53, 443,
  4533, 8191), 12 GiB memory limit, 8192 pids.
- System-wide changes: new user/group `gamer`, udev rules for `/dev/uinput` and `/dev/uhid`
  (group `input`, Wolf's `85-wolf.rules` verbatim) and firewall ports below. Nothing else.

## Ports (LAN only)

Opened only on the wired LAN interface (`en*`) in `networking.firewall.interfaces`; tailscale0
is already a trusted interface. Nothing on the VPN bridge, podman bridges or a public address,
and do not forward them on the router.

| Port | Use |
|---|---|
| 47989/tcp | HTTP: serverinfo, pairing, the PIN page |
| 47984/tcp | HTTPS (paired clients) |
| 48010/tcp | RTSP session setup |
| 47999/udp | control |
| 48100/udp | video |
| 48200/udp | audio |

mDNS discovery is not opened: add the host in Moonlight by IP. The smoke test (`--only gaming`)
checks they are listening and accepted on `en*` only.

## Pairing Moonlight (owner steps)

1. Chromebook: install **Moonlight** (Android app from the Play Store, or the Linux build).
   Same LAN, or over Tailscale.
2. Add the host by IP (`192.168.1.67`, or the tailnet name/IP). Moonlight shows a 4-digit PIN.
3. With Moonlight still showing the PIN, open `https://dash.sandstorm.chat/moonlight-pin` (admin
   login) and enter the PIN on the page it opens. Do not open plain `:47989/pin/`: without the
   one-time `#secret` Wolf answers "key not found". Wolf only writes that secret to its log, so
   `homelab-wolf-pin` copies the newest link to `/run/wolf-pin/latest.json` and the dashboard
   redirects to it if it is under 5 minutes old (otherwise it shows "start pairing first" and
   retries every 3 s). The redirect target is plain HTTP on the LAN; pairing only works from the
   LAN. Entering the PIN is still the owner's step.
4. The host shows the one app **Steam**. Start it. The first launch takes a while (Steam
   downloads and updates itself, about 2 GB), the screen can stay dark for a minute.
5. Log in to Steam yourself in the stream (Steam Guard code on your phone). The agent never
   handles credentials.

**Shared Steam home.** Every paired device uses one `app_state_folder`, `shared` (`/srv/apps/wolf/shared`): one Steam login and one set of installs for all devices. `wolf-render-config` sets it at each Wolf start; the first time, it moved the folder holding a Steam login (else the oldest client's) there. A device paired later gets its own folder until Wolf next restarts.

**One device at a time.** Because of the shared home, a second device's Steam exits at once ("Steam is already running") while another device's session is still open, even a disconnected one Moonlight never quit. The gaming watcher therefore ends older devices' sessions as soon as a newer device connects (`one_client_only` in `homelab-gaming.py`, logged by `homelab-gaming-watch`); if the first try from the new device fails, reconnect once.

Re-pairing the same Chromebook is fine, but Wolf keeps one home per paired client: **check
`GET /api/v1/clients` (`app_state_folder`) and `ls /srv/apps/wolf` after pairing**. If a second
client appears you will see a second Steam home; log in once per client, or keep one device.

## Where things live (Steam login and games persist)

| What | Where | Notes |
|---|---|---|
| Steam client, login, settings, saves of Steam Cloud games | `rpool/apps/wolf` -> `/srv/apps/wolf/<client folder>/Steam` (container `/home/retro`) | NVMe, 80 GB quota, sanoid hourly + syncoid replica like other app state |
| Proton prefixes (`compatdata`), shader cache | `/srv/apps/wolf/{compat,shadercache}` | NVMe: many small files; prefixes hold non-Steam save games |
| Installed Steam games | `tank/games` -> `/tank/games/steam` (container `.../Steam/steamapps`) | HDD mirror, `recordsize=1M`, `compression=zstd` |
| DRM-free installed games | `/tank/games/library/<name>` (container `/games/<name>`) | made by `homelab-game-install` |
| Downloads in progress / archives | `/tank/games/incoming` | qBittorrent category `games` |

`tank/games` is not snapshotted (games are re-downloadable; saves live on the NVMe side). Size
it from the free space: tank has about 5.7 TB free, rpool about 665 GB, so the library is on
tank and only hot, small state is on NVMe. Hot games that stutter from the HDD can be moved:
Steam > Storage lets you add a library folder on NVMe (create a dataset for it first).
Measured on this host: the Steam client plus Linux runtime (3.07 GB) compress to 1.51 GB with
zstd-3 (2.0x); game assets compress little, so expect 1.0-1.3x on real libraries.
Datasets are created by `homelab-gaming-datasets.service` (idempotent, never modifies an
existing one). `disko.nix` is untouched.

## Adding games

- **Steam store games**: install from Steam in the stream; they land in `tank/games/steam`.
- **DRM-free copies the owner has the right to use** (GOG, itch, Humble, own backups):
  `sudo homelab-game-install <url|magnet|path> [--name NAME] [--exe REL]`.
  - `url`: http(s), downloaded with curl into `/tank/games/incoming`.
  - `magnet` / `.torrent` (file or URL): added to the qBittorrent behind the VPN with category
    `games`, save path `/tank/games/incoming/<name>`; credentials come from sops (the same
    qBittorrent password the reapers use) and are never printed. Note that qBittorrent's
    stalled and dead-swarm reapers apply to all categories.
  - `path`: a file or folder already on the server (never deleted).
  - Supported content: Inno Setup installers (GOG, many itch/Humble `.exe`; unpacked with
    `innoextract`, no Wine needed), zip/7z/tar archives of a ready-to-run game, game folders,
    native Linux archives (use `--compat ''`).
  - The game is unpacked to `/tank/games/library/<name>`, owned by `gamer`, the executable is
    detected (GOG `goggame-*.info` names the primary play task, otherwise the best `.exe`;
    override with `--exe`), and a Steam **non-Steam shortcut** is written into the Steam user's
    `shortcuts.vdf` with Proton (`proton_experimental`) set through `CompatToolMapping`.
    It then shows under Library > Non-Steam games. The first launch builds a Proton prefix.
  - Steam rewrites those files on exit, so registration only happens while no stream is running,
    and only after the owner logged in once. Otherwise the game is installed, recorded in
    `/tank/games/registry.json`, and the tool exits with code 3: run
    `sudo homelab-game-install sync` after the stream ends. `list` shows pending/registered,
    `remove NAME --yes` unregisters and deletes the library folder.
  - Fallback for installers that are not Inno Setup (MSI, NSIS, InstallShield): the tool stops
    with a clear message. Copy the installer into the library, add it by hand in Steam as a
    non-Steam game (Add a Game > Add a Non-Steam Game, `/games/...`), force Proton in its
    Properties > Compatibility, run it once and let it install into the prefix, then add the
    installed executable the same way.
  - Not supported on purpose: cracked games or anything that removes DRM.
- Why shortcuts in Steam rather than Lutris/Heroic in a second Wolf app: one app, one login,
  one controller layout, Proton from Steam and Steam Input work, and nothing extra is exposed.

## Gaming mode (RAM and CPU)

RAM is the constraint: 23.4 GiB total, ZFS ARC capped at 8 GiB (95% hit rate), the apps about
7 GiB, about 7.7 GiB available at steady state. A game needs more than that. `homelab-gaming-watch`
polls Wolf's API every 5 s; the first session turns gaming mode on, the end of the last one
(after 90 s) turns it off:

- ZFS ARC ceiling lowered live to 2 GiB (`/sys/module/zfs/parameters/zfs_arc_max`), restored
  afterwards: this frees about 6 GiB within seconds.
- Heavy background jobs: their timers are stopped, running instances are **frozen** (cgroup
  freezer, nothing is killed, they resume where they were) and their CPU/IO weight is set to 1:
  `music-migration-transcode`, `music-opus-convert`, `homelab-storage-scan`, `beets-import`,
  `homelab-autofix` (list: `homelab.gaming.pauseServices`); the
  `octo-sonic` container is paused with `podman pause`.
  `immich-machine-learning` is only deprioritized (lowest CPU/IO weight, `deprioritizeServices`), never frozen:
  gunicorn kills a worker that was frozen longer than its timeout (D-20261215-3).
  Never touched: Vaultwarden, Authentik, immich-server, Notesnook, Navidrome, Postgres, and the
  music migration copy (`music-migration-rsync`).
- CPU energy preference `performance` (`homelab-epp`), back to the previous value afterwards.
- The session container gets CPU shares 2048 and block IO weight 800 (so it wins against the rest).

Manual: `sudo homelab-gaming-mode on [--hours 4]` / `off` / `status` (manual mode stays on until
`off` or the timeout). Robustness: leaving is exact (state in `/run/homelab-gaming/state.json`),
the watcher restores on stop and restart, and `homelab-gaming-watchdog.timer` (every minute)
restores if Wolf is gone or the watcher died.

Measured on this server (trial session, Steam client running, nothing else changed): available
RAM 5.6 GiB before, 11.4 GiB 10 s after gaming mode on (ARC 8.1 -> 2.0 GiB), about 9.4 GiB while
the Steam client runs (session container 1.4 GiB, Wolf 0.4 GiB). VRAM: 4 GiB total (RX 5500 XT),
idle 11 MiB, Steam Big Picture through the virtual compositor 90-320 MiB: a modern game gets
about 3.5 GiB, so use medium textures. If you want a permanent saving as well, lower
`zfs_arc_max` in `modules/base/zfs.nix`.

## Dashboard / status file

`/run/homelab-gaming/status.json` (world readable, rewritten every 5 s while the watcher runs):

```json
{"updated": 1796920452, "wolf_up": true, "active": true, "sessions": 1, "app": "Steam",
 "game": {"app_id": 1234, "name": "..."}, "gaming_mode": true, "gaming_mode_since": 1796920441,
 "paused": {"timers": [], "frozen": [], "containers": []},
 "gpu": {"vram_used_mib": 317, "vram_total_mib": 4080, "busy_percent": 21},
 "memory": {"available_mib": 10454, "arc_mib": 2047, "arc_max_mib": 2048}}
```

`game` is found from Steam's `SteamLaunch AppId=` wrapper (null at the Steam menu) and named
from the app manifest or `registry.json`. No client addresses are exposed.

## Operations

- Logs: `journalctl -u podman-wolf`; the session container logs go to the journal as
  `WolfSteam_<id>` (Steam, sway, Proton noise: check the app's level, podman tags stderr `err`).
- Smoke test: `sudo scripts/smoke-test.sh --only gaming`.
- Restart: `systemctl restart podman-wolf` ends the stream. Steam and its login are untouched.
- First deploy pulls about 6 GB of images (`wolf-prepull.service`, does not block the deploy).

## Upgrading Wolf

The images are pinned by digest (`wolfImage`, `steamImage`, `pulseImage` in `gaming.nix`). To
bump: pull the new `stable`/`fedora` images on the server, copy the index digests, diff
`modules/apps/gaming/wolf-gstreamer.toml` against a fresh default `config.toml` (start Wolf with
an empty `/etc/wolf`; keep only the `va` H.264/HEVC entries), check `config_version`, test a
session, then commit.

## Troubleshooting

| Symptom | Check |
|---|---|
| Moonlight cannot find or reach the host | Add by IP; `sudo scripts/smoke-test.sh --only gaming` (ports, `gaming.lan-only`); are you on the LAN or Tailscale? |
| Pairing PIN page not reachable | `curl http://<ip>:47989/serverinfo`; `systemctl status podman-wolf` |
| Black screen for a minute at first launch | Steam is bootstrapping; `journalctl -u podman-wolf -f` and the `WolfSteam_` lines |
| Session starts and dies at once | `journalctl --since -5min \| grep WolfSteam`; common causes: a mount source missing, permission denied in `/home/retro` |
| Stutter / low fps | Software encoding must never happen: `journalctl -u podman-wolf -b \| grep encoder` shows `va`; `homelab-gaming-mode status` (is gaming mode on? ARC 2 GiB?); game on the HDD: move it to an NVMe library |
| Out of memory in the game | Session cap `homelab.gaming.sessionMemoryGiB`; lower textures; check `homelab-gaming-mode status` |
| Controller not detected | udev rules active (`udevadm control --reload; udevadm trigger`), `ls -l /dev/uinput` is group input |
| Game from `homelab-game-install` missing | exit code 3 (pending): `sudo homelab-game-install sync` with no stream running |
| Steam login lost | Wolf keeps one home per paired client; see Pairing |
