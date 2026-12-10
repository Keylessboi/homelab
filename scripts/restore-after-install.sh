#!/usr/bin/env bash
# Post-install restore for awesomemediaserver (k3s -> NixOS). Run as root ON THE SERVER, after the
# full configuration is switched on (nixos-rebuild switch --flake .#awesomemediaserver).
#
#   restore-after-install.sh --list
#   restore-after-install.sh --step pool-new [--step pool-old ...]   (or --step a,b,c)
#   restore-after-install.sh --all           (everything up to start-apps, NOT music-cutover)
#   DRY_RUN=1 ...                            print mutating commands instead of running them
#   FORCE=1 ...                              re-run a step that is already marked done
#
# Every step is a function (step_<name with _>), idempotent through a done-marker in
# /root/restore.state (copy steps) or through state checks (pools, mounts, DB). Logs go to
# /root/restore.log. Secret files are never read or printed: key files are only passed to
# `zfs load-key` by path and tested with `test -s`; dumps are streamed, never shown.
#
# Design decisions (details in docs/migration-data-map.md "Restore procedure"):
#  * Music: until the 3 TB copy finishes, the OLD pool's music dir is bind-mounted read-only over
#    /tank/media/library/music so every reader works. The real directory underneath stays
#    reachable through a NON-recursive bind of the whole dataset (/mnt/tank-media-real): a plain
#    `mount --bind /tank/media X` does not carry sub-mounts, so X/library/music is the real
#    directory even while the old music is mounted on top. The resumable rsync (systemd
#    transient unit, restore-music-rsync) writes there. While the bind is active the apps that
#    write into the library (cellarr, lidarr-downloader, octo, beets, reapers) are NOT started.
#  * Notesnook Mongo: mongorestore of the dump into a fresh replica set, NOT the raw data dir.
#    The raw dir's replica-set config holds the old Kubernetes pod hostname, so the node cannot
#    find itself in the config and never becomes primary; fixing that needs a standalone start
#    and dropping the `local` database (kept as fallback: --step notesnook-mongo-raw). The data
#    is tiny (notesnook 703 docs, identity 10 docs) so the dump restore is the safer route.
#  * Postgres: roles come from the NixOS config + sops (postgres.nix, immich module), NOT from
#    globals.sql (that file carries password hashes and would fight the sops-managed passwords).
#    Dumps are restored with --no-owner --no-acl --role=<owner>; extensions are pre-created by the
#    superuser and filtered out of the restore list.
#  * Immich stores absolute asset paths in its DB (the k3s pod mounted the library at /data;
#    here it is /tank/apps/immich/library and /data is a symlink to /tank/media), so
#    --step immich-paths rewrites them.
set -euo pipefail

# ----------------------------------------------------------------------------- configuration
LOG=${LOG:-/root/restore.log}
STATE=${STATE:-/root/restore.state}
POOL=tank
NEW_TMP_NAME=${NEW_TMP_NAME:-newtank}
OLD_GUID=${OLD_GUID:-2270423588053359763}
OLD_NAME=oldtank
OLD_ALTROOT=/oldtank
KEYDIR=/etc/zfs/keys
OLD_KEY=$KEYDIR/oldtank.key
STAGE=${STAGE:-/tank/migration-staging}
MUSIC_SRC=${MUSIC_SRC:-$OLD_ALTROOT/extra/nfs-csi/data/media/music}
MUSIC_DST=/tank/media/library/music
MEDIA_REAL=/mnt/tank-media-real
MUSIC_REAL=$MEDIA_REAL/library/music
MEDIA_UID=1000   # media
MEDIA_GID=1001
MUSIC_UNIT=restore-music-rsync
MUSIC_LOG=/root/music-rsync.log
PGDUMPS=${PGDUMPS:-/tank/backups/postgres}
MONGO_ARCHIVE=${MONGO_ARCHIVE:-/tank/backups/notesnook/mongo.archive.gz}
MONGO_DIR=/srv/apps/notesnook-mongo
IMMICH_LIB=/tank/apps/immich/library
IMMICH_CACHE=/srv/apps/immich-cache
L2ARC_DEV=/dev/disk/by-partlabel/disk-nvme-l2arc
RSYNC_BASE=(-aHAX --numeric-ids)
DRY_RUN=${DRY_RUN:-0}
FORCE=${FORCE:-0}
LOADED_KEY=""
SELF=$(readlink -f "${BASH_SOURCE[0]}")

# ----------------------------------------------------------------------------- helpers
ts() { date '+%F %T'; }
log() { printf '%s [%s] %s\n' "$(ts)" "${CUR_STEP:-main}" "$*"; }
warn() { printf '%s [%s] WARN: %s\n' "$(ts)" "${CUR_STEP:-main}" "$*" >&2; }
die() { printf '%s [%s] ERROR: %s\n' "$(ts)" "${CUR_STEP:-main}" "$*" >&2; exit 1; }
run() { log "+ $*"; [ "$DRY_RUN" = 1 ] && return 0; "$@"; }

is_done() { [ "$FORCE" != 1 ] && [ -e "$STATE/$1" ]; }
mark_done() { [ "$DRY_RUN" = 1 ] || { mkdir -p "$STATE"; date -Is > "$STATE/$1"; }; }

unit_exists() { systemctl cat "$1" >/dev/null 2>&1; }
unit_active() { systemctl is-active -q "$1" 2>/dev/null; }
svc_stop() { local u; for u in "$@"; do if unit_exists "$u" && { unit_active "$u" || systemctl is-failed -q "$u" 2>/dev/null; }; then run systemctl stop "$u" || warn "could not stop $u"; fi; done; }
svc_start() { local u; for u in "$@"; do if unit_exists "$u"; then run systemctl start "$u" || warn "FAILED to start $u"; else warn "unit $u not present (module disabled?)"; fi; done; }

uid_of() { id -u "$1" 2>/dev/null || die "user '$1' does not exist (is the full configuration switched on?)"; }
gid_of() { id -g "$1" 2>/dev/null || die "user '$1' does not exist"; }

wait_for() { # desc timeout cmd...
  local desc=$1 t=$2 i=0; shift 2
  while ! "$@" >/dev/null 2>&1; do
    i=$((i + 2)); [ "$i" -gt "$t" ] && die "timeout waiting for: $desc"
    sleep 2
  done
}

pool_imported() { zpool list -H -o name 2>/dev/null | grep -qx "$1"; }
ds_exists() { zfs list -H -o name "$1" >/dev/null 2>&1; }
ensure_ds() { local d=$1; shift; ds_exists "$d" || run zfs create -p "$@" "$d"; }

# Remove empty-directory/symlink stubs created on the root dataset under a mountpoint that is
# not mounted (systemd-tmpfiles ran before the pool was there); ZFS refuses to mount otherwise.
clear_stubs() {
  local p=$1
  findmnt -rn -M "$p" >/dev/null 2>&1 && return 0
  [ -d "$p" ] || return 0
  if find "$p" -mindepth 1 ! -type d ! -type l -print -quit | grep -q .; then
    die "regular files exist under unmounted $p (on the root dataset); look at them first: find $p -type f | head"
  fi
  [ -z "$(find "$p" -mindepth 1 -print -quit)" ] || { log "removing empty stub dirs/symlinks under $p"; run find "$p" -mindepth 1 -delete; }
}

# Mount every mountable, key-loaded filesystem of one pool (never `zfs mount -a`: that would also
# mount other pools).
mount_pool() {
  local pool=$1 name mounted canmount mp ks
  while IFS=$'\t' read -r name mounted canmount mp ks; do
    [ "$mounted" = yes ] && continue
    [ "$canmount" = on ] || continue
    case $mp in none|legacy|-) continue ;; esac
    [ "$ks" = unavailable ] && { warn "skip $name: key not loaded"; continue; }
    run zfs mount "$name" || warn "could not mount $name"
  done < <(zfs list -H -r -t filesystem -o name,mounted,canmount,mountpoint,keystatus "$pool")
}

# Load the key of every encryption root of a pool that is still locked, trying the key files
# given (first one that passes a dry run wins).
load_keys() {
  local pool=$1; shift
  local roots r k ok
  roots=$(zfs list -H -r -o encryptionroot,keystatus "$pool" | awk '$2=="unavailable"{print $1}' | sort -u)
  for r in $roots; do
    ok=0
    for k in "$@"; do
      [ -s "$k" ] || continue
      if zfs load-key -n -L "file://$k" "$r" >/dev/null 2>&1; then
        run zfs load-key -L "file://$k" "$r"; ok=1; LOADED_KEY=$k; break
      fi
    done
    [ "$ok" = 1 ] || die "no key file unlocks $r (tried: $*)"
  done
}

stage() { echo "$STAGE/$1"; }
need_stage() { [ -d "$(stage "$1")" ] || die "staging copy $(stage "$1") not found"; }

check_space() { # src dstdir
  [ "${SKIP_SPACE_CHECK:-0}" = 1 ] && return 0
  local need avail
  need=$(du -sb "$1" 2>/dev/null | cut -f1); avail=$(df -B1 --output=avail "$2" | tail -1 | tr -d ' ')
  [ "$avail" -gt $((need + need / 20)) ] || die "not enough space in $2 for $1 (need $need bytes, have $avail)"
}

# copy_tree <src> <dst> <uid:gid|-> [extra rsync args...]
copy_tree() {
  local src=$1 dst=$2 own=$3; shift 3
  local args=("${RSYNC_BASE[@]}")
  [ -d "$src" ] || die "missing source $src"
  run mkdir -p "$dst"
  [ "$own" = - ] || { args+=(--chown="$own"); run chown "$own" "$dst"; }
  check_space "$src" "$dst"
  run rsync "${args[@]}" "$@" "$src/" "$dst/"
}

# ----------------------------------------------------------------------------- unit groups
NOTESNOOK_UNITS=(podman-notesnook-db podman-notesnook-garage podman-notesnook-identity podman-notesnook-sync podman-notesnook-sse podman-notesnook-monograph)
# Units that write into the music library (or delete based on it): kept off while the old pool's
# music is bind-mounted read-only.
LIBRARY_WRITERS=(podman-cellarr-sidecar podman-cellarr podman-lidarr-downloader podman-octo podman-applemusic-decryptor
  beets-import.timer seed-reaper.timer qbit-stalled-reaper.timer qbit-dead-pruner.timer
  qbit-protected-forcestart.timer lidarr-slskd-stale-reaper.timer soulseek-cleanup.timer)
ALL_APP_UNITS=(
  "${LIBRARY_WRITERS[@]}"
  beets-import.service seed-reaper.service qbit-stalled-reaper.service qbit-dead-pruner.service
  qbit-protected-forcestart.service lidarr-slskd-stale-reaper.service soulseek-cleanup.service
  podman-octo-sonic podman-octo-yt-dlp-shim podman-bgutil-provider podman-lucida-solver
  podman-qui podman-seedboxapi podman-socks5 podman-applemusic-wrapper
  qbittorrent.service slskd.service navidrome.service
  immich-server.service immich-machine-learning.service
  podman-vaultwarden podman-authentik-worker podman-authentik-server
  "${NOTESNOOK_UNITS[@]}"
  sftpgo.service
)

music_bind_active() { [ -n "$(findmnt -rn -M "$MUSIC_DST" -o SOURCE 2>/dev/null)" ]; }

# ----------------------------------------------------------------------------- steps
step_preflight() {
  [ "$(id -u)" = 0 ] || die "run as root"
  local c
  for c in zpool zfs rsync podman systemctl runuser findmnt systemd-run; do command -v "$c" >/dev/null || die "missing command: $c"; done
  log "zfs: $(zfs version 2>/dev/null | head -1 | tr '\n' ' ')"
  log "hostId: $(hostid)"
  uid_of media >/dev/null
  for c in postgresql.service immich-server.service podman-notesnook-db.service navidrome.service qbittorrent.service; do
    unit_exists "$c" && log "unit ok: $c" || warn "unit $c missing: switch to the FULL configuration first"
  done
  zpool list -H -o name,size,health 2>/dev/null | sed 's/^/pool: /'
  zpool import 2>/dev/null | grep -E 'pool:|id:' | sed 's/^/importable: /' || true
  df -h /srv/apps /srv/scratch 2>/dev/null || true
}

step_pool_new() {
  # 1. Name clash: with two pools called "tank" attached, boot imported (rw) whichever came first.
  if pool_imported "$POOL"; then
    local g; g=$(zpool get -H -o value guid "$POOL")
    if [ "$g" = "$OLD_GUID" ]; then
      warn "the OLD pool is imported under the name '$POOL' (boot.zfs.extraPools). Removing the L2ARC device it may have grabbed, then exporting."
      zpool status -P "$POOL" | grep -q "$(readlink -f "$L2ARC_DEV" 2>/dev/null || echo __none__)" \
        && { run zpool remove "$POOL" "$L2ARC_DEV" || warn "cache removal failed; check zpool status"; }
      run zpool export "$POOL" || die "cannot export old pool (busy?); stop whatever uses /tank and retry"
    else
      log "pool $POOL already imported (guid $g), not the old one"
    fi
  fi
  # 2. Import the new pool renamed.
  if ! pool_imported "$POOL"; then
    pool_imported "$NEW_TMP_NAME" && run zpool export "$NEW_TMP_NAME"
    run zpool import -f -N "$NEW_TMP_NAME" "$POOL" || die "import of $NEW_TMP_NAME failed; run 'zpool import' to see what is visible"
  fi
  # 3. Key location and mountpoint.
  local kl
  kl=$(zfs get -H -o value keylocation "$POOL")
  LOADED_KEY=""
  load_keys "$POOL" "$KEYDIR/tank.key" "$KEYDIR/tank-new.key"
  if [ -n "$LOADED_KEY" ] && [ "$LOADED_KEY" != "$KEYDIR/tank.key" ]; then
    warn "only $LOADED_KEY unlocks the pool; copying it to $KEYDIR/tank.key (old file saved as tank.key.pre-restore) so zfs-load-key-tank works at boot"
    [ -e "$KEYDIR/tank.key" ] && run cp -p "$KEYDIR/tank.key" "$KEYDIR/tank.key.pre-restore"
    run install -m 0400 -o root -g root "$LOADED_KEY" "$KEYDIR/tank.key"
  fi
  [ "$kl" = "file://$KEYDIR/tank.key" ] || run zfs set keylocation="file://$KEYDIR/tank.key" "$POOL"
  [ "$(zfs get -H -o value mountpoint "$POOL")" = /tank ] || run zfs set mountpoint=/tank "$POOL"
  # children that carry a local mountpoint under the temporary name
  local n v
  while IFS=$'\t' read -r n v; do
    case $v in "/$NEW_TMP_NAME"*) run zfs inherit mountpoint "$n" ;; esac
  done < <(zfs get -H -r -s local -o name,value mountpoint "$POOL")
  # 4. Datasets the config expects.
  ensure_ds tank/apps
  ensure_ds tank/media -o recordsize=1M
  ensure_ds tank/backups
  ensure_ds tank/migration-staging
  ds_exists tank/replicas || run zfs create -o mountpoint=none -o canmount=off tank/replicas
  ds_exists tank/replicas/rpool || run zfs create -o mountpoint=none -o canmount=off tank/replicas/rpool
  [ "$(zfs get -H -o value acltype tank/media)" != off ] || warn "acltype=off on tank/media: rsync -A will warn; consider 'zfs set acltype=posixacl xattr=sa' on tank"
  # 5. Mount.
  clear_stubs /tank
  mount_pool "$POOL"
  findmnt -rn -M /tank/media >/dev/null || [ "$DRY_RUN" = 1 ] || die "/tank/media is not mounted"
  # 6. Directories the modules expect (ownership matches the modules; tmpfiles fixes the rest).
  local d
  for d in /tank/media/library/music /tank/media/library/spatial /tank/media/library/books \
           /tank/media/downloads/torrents /tank/media/downloads/soulseek /tank/media/downloads/beets-inbox; do
    run install -d -o "$MEDIA_UID" -g "$MEDIA_GID" -m 0775 "$d"
  done
  run install -d -m 0755 /tank/backups/postgres /tank/backups/notesnook
  run install -d -m 0750 /tank/apps/notesnook /tank/apps/notesnook/garage /tank/apps/notesnook/garage/meta \
      /tank/apps/notesnook/garage/data /tank/apps/notesnook/identity /tank/apps/notesnook/identity/keystore \
      /tank/apps/notesnook/identity/dataprotection
  run install -d -o "$MEDIA_UID" -g "$MEDIA_GID" -m 0755 /tank/apps/beets
  run install -d -m 0755 /tank/apps/seedboxapi
  run install -d -m 0755 /tank/apps/immich
  # compat symlinks (/data -> /tank/media, media -> library, torrents -> downloads/torrents ...)
  run systemd-tmpfiles --create || warn "tmpfiles --create reported errors"
  # services that depend on the pool (best effort)
  run systemctl reset-failed zfs-import-tank.service zfs-load-key-tank.service zfs-l2arc-tank.service 2>/dev/null || true
  svc_start zfs-l2arc-tank.service zfs-replicas-parent.service
  zpool status "$POOL" | head -12
  zfs list -r -o name,used,avail,mountpoint,keystatus "$POOL"
}

step_pool_old() {
  if pool_imported "$OLD_NAME"; then
    log "$OLD_NAME already imported"
  else
    if pool_imported "$POOL" && [ "$(zpool get -H -o value guid "$POOL")" = "$OLD_GUID" ]; then die "old pool is imported as '$POOL'; run pool-new first"; fi
    # read-only, altroot /oldtank (so old /extra -> /oldtank/extra), no mounting yet (-N).
    run zpool import -f -N -o readonly=on -R "$OLD_ALTROOT" "$OLD_GUID" "$OLD_NAME" \
      || die "old pool import failed (guid $OLD_GUID); check 'zpool import'"
  fi
  [ -s "$OLD_KEY" ] || die "$OLD_KEY missing"
  # Encryption roots are detected per dataset (-r would also work if everything shares one root,
  # but separate roots would be missed). The key is always passed with -L because the pool's own
  # keylocation points at the old key path.
  load_keys "$OLD_NAME" "$OLD_KEY"
  mount_pool "$OLD_NAME"
  zpool get -H -o property,value readonly "$OLD_NAME" | tr '\t' ' '
  if [ -d "$MUSIC_SRC" ]; then
    log "music source present: $MUSIC_SRC ($(find "$MUSIC_SRC" -maxdepth 1 -mindepth 1 | wc -l) top-level entries)"
  else
    warn "$MUSIC_SRC not found. Mounted old datasets:"; zfs list -r -o name,mountpoint,mounted "$OLD_NAME"
    [ "$DRY_RUN" = 1 ] || die "music source missing"
  fi
}

# Writes labels on the OLD pool disk (read-write import + export): only needed because two pools
# named "tank" make boot.zfs.extraPools ambiguous after a reboot. Alternative: unplug the old disk.
step_rename_old_pool() {
  [ "${CONFIRM:-0}" = 1 ] || die "this does a read-write import of the old pool to rename it on disk (reversible: rename back to 'tank'); rerun with CONFIRM=1"
  pool_imported "$OLD_NAME" && run zpool export "$OLD_NAME"
  run zpool import -f -N "$OLD_GUID" "$OLD_NAME"
  run zpool export "$OLD_NAME"
  log "old pool is now called '$OLD_NAME' on disk; re-run: --step pool-old (and music-bind if you rebooted)"
}

step_stop_apps() {
  log "stopping app units (postgresql, caddy, podman networks stay up)"
  svc_stop "${ALL_APP_UNITS[@]}"
  unit_active "$MUSIC_UNIT.service" && log "(music rsync keeps running)"
  true
}

step_music_bind() {
  [ -d "$MUSIC_SRC" ] || die "old music source not mounted (run pool-old)"
  [ -n "$(find "$MUSIC_SRC" -mindepth 1 -maxdepth 1 -print -quit)" ] || die "$MUSIC_SRC is empty; refusing to overlay"
  # 1. non-recursive bind of the media dataset = path to the REAL directory, always.
  run mkdir -p "$MEDIA_REAL"
  findmnt -rn -M "$MEDIA_REAL" >/dev/null || run mount --bind /tank/media "$MEDIA_REAL"
  # / is a shared mount: without this the music overlay below propagates into $MEDIA_REAL too
  # and hides the real directory. make-private first, then drop any propagated copy.
  run mount --make-private "$MEDIA_REAL"
  if findmnt -rn -M "$MUSIC_REAL" >/dev/null; then run umount "$MUSIC_REAL"; fi
  run install -d -o "$MEDIA_UID" -g "$MEDIA_GID" -m 0775 "$MUSIC_REAL"
  if [ "$DRY_RUN" != 1 ]; then
    [ "$(findmnt -rn -T "$MUSIC_REAL" -o SOURCE)" = "$(findmnt -rn -M /tank/media -o SOURCE)" ] || die "$MUSIC_REAL is not on tank/media"
  fi
  # 2. old music over the library path, read-only.
  if music_bind_active; then
    log "$MUSIC_DST already overlaid"
  else
    run mount --bind "$MUSIC_SRC" "$MUSIC_DST"
    run mount -o remount,bind,ro "$MUSIC_DST"
  fi
  log "apps read the OLD library at $MUSIC_DST; the real (partial) one is at $MUSIC_REAL"
  findmnt -rn -M "$MUSIC_DST" -o TARGET,SOURCE,OPTIONS || true
  log "after a reboot: re-run pool-old, music-bind, music-rsync-start (mounts are not persistent by design)"
}

step_music_rsync_start() {
  music_bind_active || warn "music bind not active: the rsync does not need it, but the apps will see only the partial copy"
  findmnt -rn -M "$MEDIA_REAL" >/dev/null || die "run music-bind first ($MEDIA_REAL not mounted)"
  if unit_active "$MUSIC_UNIT.service"; then log "already running"; return 0; fi
  run systemd-run --unit="$MUSIC_UNIT" --collect --description="music library copy from old pool" \
    -p Nice=15 -p IOSchedulingClass=idle -p Restart=on-failure -p RestartSec=120 \
    -p StartLimitIntervalSec=0 --setenv=PATH="$PATH" \
    /usr/bin/env bash "$SELF" --step music-rsync-worker
  log "started; follow with: --step music-rsync-status   or   journalctl -fu $MUSIC_UNIT   or   tail -f $MUSIC_LOG"
}

step_music_rsync_worker() { # runs inside the transient unit; resumable: re-running just continues
  findmnt -rn -M "$MEDIA_REAL" >/dev/null || die "$MEDIA_REAL not mounted"
  [ -d "$MUSIC_SRC" ] && [ -n "$(find "$MUSIC_SRC" -mindepth 1 -maxdepth 1 -print -quit)" ] || die "source $MUSIC_SRC missing/empty"
  [ "$(findmnt -rn -T "$MUSIC_REAL" -o SOURCE)" = "$(findmnt -rn -M /tank/media -o SOURCE)" ] || die "dest $MUSIC_REAL is not on tank/media"
  # No --delete here (apps are reading); --chown makes uid/gid media regardless of the old gid 1000.
  rsync "${RSYNC_BASE[@]}" --chown="$MEDIA_UID:$MEDIA_GID" --partial --partial-dir=.rsync-partial \
    --info=stats2 --log-file="$MUSIC_LOG" "$MUSIC_SRC/" "$MUSIC_REAL/"
  log "music copy pass finished OK (run --step music-cutover when ready)"
}

step_music_rsync_status() {
  systemctl status "$MUSIC_UNIT.service" --no-pager -n 5 2>&1 | head -15 || true
  [ -f "$MUSIC_LOG" ] && tail -n 5 "$MUSIC_LOG"
  zfs list -o name,used,avail,refer tank/media
  music_bind_active && echo "music bind: ACTIVE (apps read the old pool)" || echo "music bind: not active"
}

step_music_cutover() {
  findmnt -rn -M "$MEDIA_REAL" >/dev/null || die "$MEDIA_REAL not mounted (nothing to cut over)"
  [ -n "$(find "$MUSIC_SRC" -mindepth 1 -maxdepth 1 -print -quit)" ] || die "source empty; refusing --delete"
  log "stopping everything that touches the library"
  svc_stop "$MUSIC_UNIT.service"
  step_stop_apps
  # final pass: exact mirror of the old library (anything only on the new side is removed)
  local args=("${RSYNC_BASE[@]}" --chown="$MEDIA_UID:$MEDIA_GID" --delete-after --partial-dir=.rsync-partial --log-file="$MUSIC_LOG")
  run rsync "${args[@]}" --info=stats2 "$MUSIC_SRC/" "$MUSIC_REAL/"
  # verify: a dry run must find nothing left to do
  local left
  left=$(rsync "${args[@]}" -n --itemize-changes "$MUSIC_SRC/" "$MUSIC_REAL/" | grep -c -E '^[<>ch.*][fdLDS]' || true)
  log "items still different after the final pass: $left"
  if [ "$left" != 0 ] && [ "${FORCE:-0}" != 1 ] && [ "$DRY_RUN" != 1 ]; then
    die "verification found $left differences; inspect with: rsync ${args[*]} -n -i $MUSIC_SRC/ $MUSIC_REAL/ | head  (FORCE=1 to continue anyway)"
  fi
  music_bind_active && run umount "$MUSIC_DST"
  run umount "$MEDIA_REAL"
  run rmdir "$MEDIA_REAL" 2>/dev/null || true
  if [ "$DRY_RUN" != 1 ]; then
    [ -z "$(findmnt -rn -M "$MUSIC_DST" -o SOURCE)" ] || die "$MUSIC_DST still a mountpoint"
    log "library now served from tank/media: $(du -sh --apparent-size "$MUSIC_DST" 2>/dev/null | cut -f1)"
  fi
  mark_done music-cutover
  run systemd-tmpfiles --create || true
  step_start_apps
  log "old pool still imported read-only; export it when satisfied: zpool export $OLD_NAME"
}

# ------------------------------------------------------------------ app data placement
step_place_vaultwarden() {
  is_done place-vaultwarden && { log "done earlier (FORCE=1 to redo)"; return 0; }
  need_stage vaultwarden
  svc_stop podman-vaultwarden
  copy_tree "$(stage vaultwarden)" /srv/apps/vaultwarden -    # container runs as root; keep numeric ids
  if ls /srv/apps/vaultwarden/rsa_key.* >/dev/null 2>&1; then log "rsa_key present (sessions survive)"; else warn "no rsa_key.pem in vaultwarden data: sessions/tokens will be invalidated"; fi
  mark_done place-vaultwarden
}

step_place_notesnook_files() {
  is_done place-notesnook-files && { log "done earlier (FORCE=1 to redo)"; return 0; }
  svc_stop "${NOTESNOOK_UNITS[@]}"
  local g; g=$(stage notesnook-garage)
  need_stage notesnook-garage
  if [ -d "$g/meta" ] && [ -d "$g/data" ]; then
    copy_tree "$g/meta" /tank/apps/notesnook/garage/meta -
    copy_tree "$g/data" /tank/apps/notesnook/garage/data -
  else
    die "garage staging has no meta/ and data/ subdirs (found: $(ls "$g" | tr '\n' ' ')); garage.toml in the module expects them"
  fi
  [ -e /tank/apps/notesnook/garage/meta/node_key ] || [ -e /tank/apps/notesnook/garage/meta/db.lmdb ] \
    || warn "garage meta has neither node_key nor db.lmdb: check the layout (db_engine = lmdb in the module)"
  local i; i=$(stage notesnook-identity)
  need_stage notesnook-identity
  # old pod: subPath keystore -> /app/keystore, subPath dataprotection -> /app/.aspnet/DataProtection-Keys
  for sub in keystore dataprotection; do
    if [ -d "$i/$sub" ]; then copy_tree "$i/$sub" "/tank/apps/notesnook/identity/$sub" -
    else warn "identity staging has no $sub/ (found: $(ls "$i" | tr '\n' ' '))"; fi
  done
  # Keys are irreplaceable and tiny: keep an extra copy next to the staging data.
  [ "$DRY_RUN" = 1 ] || { mkdir -p /tank/backups/notesnook && tar -C "$i" -cf /tank/backups/notesnook/identity-keys.tar . && chmod 0600 /tank/backups/notesnook/identity-keys.tar; }
  systemctl cat podman-notesnook-identity.service 2>/dev/null | grep -q keystore \
    || warn "NOTE: modules/apps/notesnook.nix must mount identity/keystore and identity/dataprotection (fixed in repo; confirm the switched config has it: systemctl cat podman-notesnook-identity | grep -E 'keystore|dataprotection')"
  mark_done place-notesnook-files
}

step_place_navidrome() {
  is_done place-navidrome && { log "done earlier (FORCE=1 to redo)"; return 0; }
  need_stage navidrome
  local u=${NAVIDROME_USER:-navidrome}; local uid gid
  uid=$(uid_of "$u"); gid=$(gid_of "$u")
  svc_stop navidrome.service
  run install -d -o "$uid" -g "$gid" -m 0750 /srv/apps/navidrome /srv/apps/navidrome/cache
  # navidrome.db (+ -wal/-shm if present); the art cache is regenerated, so it is skipped unless asked.
  if [ "${NAVIDROME_COPY_CACHE:-0}" = 1 ] && [ -d "$(stage navidrome)/cache" ]; then
    copy_tree "$(stage navidrome)/cache" /srv/apps/navidrome/cache "$uid:$gid"
  fi
  copy_tree "$(stage navidrome)" /srv/apps/navidrome/data "$uid:$gid" --exclude=/cache/
  [ -e /srv/apps/navidrome/data/navidrome.db ] || warn "navidrome.db not found in /srv/apps/navidrome/data (layout differs? ls it)"
  mark_done place-navidrome
}

step_place_cellarr() {
  is_done place-cellarr && { log "done earlier (FORCE=1 to redo)"; return 0; }
  svc_stop podman-cellarr-sidecar podman-cellarr podman-lidarr-downloader podman-applemusic-wrapper podman-applemusic-decryptor
  local o="$MEDIA_UID:$MEDIA_GID"
  need_stage cellarr-data;                 copy_tree "$(stage cellarr-data)" /srv/apps/cellarr/data "$o"
  need_stage cellarr-sidecar-config;       copy_tree "$(stage cellarr-sidecar-config)" /srv/apps/cellarr/sidecar-config "$o"
  need_stage lidarr-downloader-config;     copy_tree "$(stage lidarr-downloader-config)" /srv/apps/cellarr/lidarr-downloader "$o"
  if [ -d "$(stage applemusic-wrapper-state)" ]; then
    copy_tree "$(stage applemusic-wrapper-state)" /srv/apps/cellarr/applemusic-wrapper-state -
  fi
  [ -e /srv/apps/cellarr/data/.migrated-from-lidarr ] && log ".migrated-from-lidarr marker present" || warn ".migrated-from-lidarr missing: cellarr would re-run the lidarr migration (needs lidarr-config-legacy)"
  log "lidarr-config-legacy stays in staging (not restored, by design)"
  mark_done place-cellarr
}

step_place_octo() {
  is_done place-octo && { log "done earlier (FORCE=1 to redo)"; return 0; }
  need_stage octo
  svc_stop podman-octo podman-octo-sonic
  copy_tree "$(stage octo)" /srv/apps/octo/config "$MEDIA_UID:$MEDIA_GID"
  mark_done place-octo
}

step_place_qui() {
  is_done place-qui && { log "done earlier (FORCE=1 to redo)"; return 0; }
  need_stage qui
  svc_stop podman-qui
  copy_tree "$(stage qui)" /srv/apps/qui "$MEDIA_UID:$MEDIA_GID"
  mark_done place-qui
}

step_place_qbittorrent() {
  is_done place-qbittorrent && { log "done earlier (FORCE=1 to redo)"; return 0; }
  need_stage qbittorrent
  svc_stop qbittorrent.service
  local s p bt cat o="$MEDIA_UID:$MEDIA_GID"
  s=$(stage qbittorrent); p=/srv/apps/qbittorrent/qBittorrent
  run install -d -o "$MEDIA_UID" -g "$MEDIA_GID" -m 0755 /srv/apps/qbittorrent "$p" "$p/config" "$p/data"
  bt=$(find "$s" -maxdepth 4 -type d -name BT_backup -print -quit)
  cat=$(find "$s" -maxdepth 4 -type f -name categories.json -print -quit)
  # qBittorrent.conf is NOT restored: the module renders it from sops (old one has the old hash/paths).
  if [ -n "$cat" ]; then run install -o "$MEDIA_UID" -g "$MEDIA_GID" -m 0644 "$cat" "$p/config/categories.json"; else warn "no categories.json in staging"; fi
  local tags; tags=$(find "$s" -maxdepth 4 -type f -name tags.json -print -quit)
  [ -n "$tags" ] && run install -o "$MEDIA_UID" -g "$MEDIA_GID" -m 0644 "$tags" "$p/config/tags.json"
  if [ -z "$bt" ]; then
    warn "no BT_backup in staging; starting with an empty torrent list"
  elif [ "${QBIT_BT_BACKUP:-auto}" = 1 ] || { [ "${QBIT_BT_BACKUP:-auto}" = auto ] && [ -n "$(find /tank/media/downloads/torrents -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; }; then
    copy_tree "$bt" "$p/data/BT_backup" "$o"
  else
    warn "BT_backup NOT restored: /tank/media/downloads/torrents is empty, resume data would point at missing files (QBIT_BT_BACKUP=1 to force). Found at: ${bt#"$s"/}"
  fi
  mark_done place-qbittorrent
}

step_place_slskd() {
  is_done place-slskd && { log "done earlier (FORCE=1 to redo)"; return 0; }
  need_stage slskd
  svc_stop slskd.service
  # old volume was /app: slskd.yml + data/ (databases) + logs. The old slskd.yml (paths /data/...,
  # old credentials) is NOT activated; it is kept as slskd.yml.migrated-old for reference.
  copy_tree "$(stage slskd)" /srv/apps/slskd "$MEDIA_UID:$MEDIA_GID" --exclude=/slskd.yml --exclude=/logs/
  if [ -e "$(stage slskd)/slskd.yml" ]; then run install -o "$MEDIA_UID" -g "$MEDIA_GID" -m 0600 "$(stage slskd)/slskd.yml" /srv/apps/slskd/slskd.yml.migrated-old; fi
  mark_done place-slskd
}

step_place_beets() {
  is_done place-beets && { log "done earlier (FORCE=1 to redo)"; return 0; }
  need_stage beets
  svc_stop beets-import.timer beets-import.service
  copy_tree "$(stage beets)" /tank/apps/beets "$MEDIA_UID:$MEDIA_GID"
  [ -e /tank/apps/beets/config.yaml ] && log "old config.yaml is at /tank/apps/beets/config.yaml: set homelab.music.beets.useGeneratedConfig = false once reviewed (it is not used by default)"
  mark_done place-beets
}

step_place_seedboxapi() {
  is_done place-seedboxapi && { log "done earlier (FORCE=1 to redo)"; return 0; }
  [ -d "$(stage seedboxapi)" ] || { warn "no seedboxapi staging; skipping (tiny, optional)"; return 0; }
  svc_stop podman-seedboxapi
  copy_tree "$(stage seedboxapi)" /tank/apps/seedboxapi -
  mark_done place-seedboxapi
}

step_place_immich() {
  is_done place-immich && { log "done earlier (FORCE=1 to redo)"; return 0; }
  svc_stop immich-server.service immich-machine-learning.service
  local u=${IMMICH_USER:-immich} uid gid; uid=$(uid_of "$u"); gid=$(gid_of "$u")
  [ -d "$IMMICH_LIB/library" ] || [ -d "$IMMICH_LIB/upload" ] || die "$IMMICH_LIB does not look like the copied Immich library (no library/ or upload/)"
  run install -d -o "$uid" -g "$gid" -m 0700 "$IMMICH_CACHE" "$IMMICH_CACHE/thumbs" "$IMMICH_CACHE/encoded-video" "$IMMICH_LIB/thumbs" "$IMMICH_LIB/encoded-video"
  # thumbs: separate PVC copy -> NVMe cache dir (the library's own thumbs/ is stale and gets shadowed by the bind mount)
  need_stage immich-thumbs
  copy_tree "$(stage immich-thumbs)" "$IMMICH_CACHE/thumbs" "$uid:$gid"
  # encoded-video lives INSIDE the library PVC: move it to the NVMe dir; the emptied tank dir stays as mountpoint.
  local ev="$IMMICH_LIB/encoded-video"
  if [ -n "$(find "$ev" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    copy_tree "$ev" "$IMMICH_CACHE/encoded-video" "$uid:$gid"
    local left
    # verify with content-level checks only (owner differs by design)
    left=$(rsync -rtn --itemize-changes "$ev/" "$IMMICH_CACHE/encoded-video/" | grep -c -E '^[<>c][fdLDS]' || true)
    if [ "$left" = 0 ]; then
      log "encoded-video copy verified; removing the original files from the tank copy"
      run find "$ev" -mindepth 1 -delete
    else
      warn "encoded-video verification found $left differences; original left in place (shadowed by the bind mount)"
    fi
  fi
  for d in thumbs encoded-video; do
    [ -e "$IMMICH_CACHE/$d/.immich" ] || { warn "$d/.immich marker missing in the migrated data: creating it (Immich's startup check only needs the file)"; run install -o "$uid" -g "$gid" -m 0644 /dev/null "$IMMICH_CACHE/$d/.immich"; }
  done
  # upload/library/profile/backups need the immich owner (old numeric owner is unknown here)
  log "chown -R $u on $IMMICH_LIB (can take several minutes)"
  run chown -hR "$uid:$gid" "$IMMICH_LIB"
  run chmod 0700 "$IMMICH_LIB"
  [ -d "$IMMICH_LIB/thumbs" ] && [ -n "$(find "$IMMICH_LIB/thumbs" -mindepth 1 -print -quit 2>/dev/null)" ] \
    && warn "stale files remain in $IMMICH_LIB/thumbs (shadowed by the bind mount, wasting HDD space). After verifying Immich: find $IMMICH_LIB/thumbs -mindepth 1 -delete (must be done with immich-server stopped, the bind is only inside its namespace)"
  mark_done place-immich
}

step_place_all() {
  step_place_vaultwarden; step_place_notesnook_files; step_place_navidrome; step_place_cellarr
  step_place_octo; step_place_qui; step_place_qbittorrent; step_place_slskd; step_place_beets
  step_place_seedboxapi; step_place_immich
  log "crowdsec: not restored (native CrowdSec has a new layout; decisions rebuild; $(stage crowdsec-config) and homelab-keys stay untouched in staging)"
}

# ------------------------------------------------------------------ PostgreSQL
PG_BIN=${PG_BIN:-}
pg_find() {
  [ -n "$PG_BIN" ] && return 0
  PG_BIN=$(systemctl show -p ExecStart --value postgresql.service 2>/dev/null | grep -o '/nix/store/[^ ;]*/bin/postgres' | head -1 | xargs -r dirname)
  [ -n "$PG_BIN" ] && [ -x "$PG_BIN/pg_restore" ] || { PG_BIN=$(dirname "$(command -v pg_restore 2>/dev/null || echo /nonexistent/x)"); }
  [ -x "$PG_BIN/pg_restore" ] || die "cannot locate pg_restore; set PG_BIN=/nix/store/...-postgresql-18.../bin"
}
pgsql() { runuser -u postgres -- "$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -tA "$@"; }

restore_db() { # db role dumpfile
  local db=$1 role=$2 dump=$3 n w ext exts work
  [ -s "$dump" ] || die "dump $dump missing/empty"
  wait_for "role $role" 90 pgsql -d postgres -c "select 1 from pg_roles where rolname='$role'"
  pgsql -d postgres -c "select 1 from pg_database where datname='$db'" | grep -q 1 \
    || run runuser -u postgres -- "$PG_BIN/psql" -X -c "CREATE DATABASE \"$db\" OWNER \"$role\""
  n=$(pgsql -d "$db" -c "select count(*) from pg_tables where schemaname='public'")
  if [ "$n" != 0 ]; then
    if [ "$FORCE" = 1 ]; then
      log "FORCE: recreating $db (had $n tables)"
      run runuser -u postgres -- "$PG_BIN/psql" -X -c "DROP DATABASE \"$db\" WITH (FORCE)"
      run runuser -u postgres -- "$PG_BIN/psql" -X -c "CREATE DATABASE \"$db\" OWNER \"$role\""
    else
      log "$db already has $n tables: skipping (FORCE=1 drops and restores)"; return 0
    fi
  fi
  work=$(mktemp -d /run/restore-pg.XXXXXX); chmod 0755 "$work"
  "$PG_BIN/pg_restore" -l < "$dump" > "$work/all.list" || die "$dump is not a readable pg_dump -Fc archive"
  grep -v 'EXTENSION' "$work/all.list" > "$work/noext.list"
  chmod 0644 "$work"/*.list
  # extensions first, as superuser (the dump's own CREATE EXTENSION entries are filtered out)
  exts=$(grep ' EXTENSION - ' "$work/all.list" | sed 's/.* EXTENSION - //; s/ .*//; s/"//g' | sort -u || true)
  for ext in $exts; do
    case " plpgsql pg_stat_statements ${SKIP_EXT:-} " in *" $ext "*) continue ;; esac
    log "extension $ext in $db"
    run runuser -u postgres -- "$PG_BIN/psql" -X -v ON_ERROR_STOP=1 -d "$db" -c "CREATE EXTENSION IF NOT EXISTS \"$ext\" CASCADE" \
      || die "cannot create extension $ext (not available in this PostgreSQL build?)"
  done
  log "pg_restore $db (owner $role) from $(basename "$dump")"
  if [ "$DRY_RUN" != 1 ]; then
    w=0
    runuser -u postgres -- "$PG_BIN/pg_restore" --no-owner --no-acl --role="$role" -L "$work/noext.list" -d "$db" \
      < "$dump" > "$work/restore.out" 2> "$work/restore.err" || w=$?
    cp "$work/restore.err" "/root/pg_restore-$db.err" 2>/dev/null || true
    log "pg_restore exit=$w, $(grep -c 'error:' "$work/restore.err" || true) error line(s) (full: /root/pg_restore-$db.err)"
    grep 'error:' "$work/restore.err" | head -5 | sed 's/^/    /' || true
    runuser -u postgres -- "$PG_BIN/psql" -X -q -d "$db" -c 'ANALYZE' || true
    log "$db: $(pgsql -d "$db" -c "select count(*) from pg_tables where schemaname='public'") public tables, size $(pgsql -d "$db" -c "select pg_size_pretty(pg_database_size('$db'))")"
  fi
  rm -rf "$work"
}

step_pg_restore() {
  pg_find
  svc_stop immich-server.service immich-machine-learning.service podman-vaultwarden podman-authentik-server podman-authentik-worker
  svc_start postgresql.service
  wait_for "postgres" 120 pgsql -d postgres -c 'select 1'
  # Roles: ensureUsers (vaultwarden, authentik) and services.immich (immich) create them at postgres start.
  restore_db immich immich "$PGDUMPS/immich.dump"
  restore_db vaultwarden vaultwarden "$PGDUMPS/vaultwarden.dump"
  restore_db authentik authentik "$PGDUMPS/authentik.dump"
  # role passwords come from sops (postgresql-passwords.service); re-assert after the restore
  unit_exists postgresql-passwords.service && run systemctl restart postgresql-passwords.service
  log "globals.sql is intentionally NOT restored (roles/passwords come from the NixOS config + sops)"
  log "database-level settings of the old immich DB (ALTER DATABASE ... SET) are not in the -Fc dump; db settings now: $(pgsql -d postgres -c "select coalesce(string_agg(setconfig::text, ';'), 'none') from pg_db_role_setting where setdatabase=(select oid from pg_database where datname='immich')" 2>/dev/null)"
}

step_immich_paths() {
  pg_find
  svc_stop immich-server.service immich-machine-learning.service
  local tbl new=$IMMICH_LIB old=${IMMICH_OLD_PREFIX:-} cnt
  if pgsql -d immich -c "select to_regclass('public.asset')" | grep -q asset; then tbl=asset
  elif pgsql -d immich -c "select to_regclass('public.assets')" | grep -q assets; then tbl=assets
  else die "no asset table in the immich database (restore first)"; fi
  if [ -z "$old" ]; then
    old=$(pgsql -d immich -c "select p from (select substring(\"originalPath\" from '^(.*?)/(upload|library)/') as p, count(*) c from public.$tbl group by 1 order by c desc limit 1) s")
  fi
  log "asset originalPath prefixes (top 5):"
  pgsql -d immich -F ' | ' -c "select coalesce(substring(\"originalPath\" from '^(.*?)/(upload|library|encoded-video|thumbs)/'), '(other)') p, count(*) from public.$tbl group by 1 order by 2 desc limit 5" | sed 's/^/    /'
  [ -n "$old" ] || die "could not detect the old media prefix; set IMMICH_OLD_PREFIX (for example /data)"
  if [ "$old" = "$new" ]; then log "paths already point at $new"; return 0; fi
  log "rewriting path columns: '$old' -> '$new'"
  [ "$DRY_RUN" = 1 ] && return 0
  # generate one UPDATE per text column named *path* in public base tables, run them in one transaction
  runuser -u postgres -- "$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -tA -d immich -v old="$old" -v new="$new" -f - > /run/immich-path-fix.sql <<'SQL'
SELECT format('UPDATE %I.%I SET %I = %L || substr(%I, %s) WHERE left(%I, %s) = %L;',
              c.table_schema, c.table_name, c.column_name, :'new', c.column_name, length(:'old') + 1,
              c.column_name, length(:'old') + 1, :'old' || '/')
  FROM information_schema.columns c
  JOIN information_schema.tables t USING (table_schema, table_name)
 WHERE c.table_schema = 'public' AND t.table_type = 'BASE TABLE'
   AND c.data_type IN ('text', 'character varying') AND c.column_name ILIKE '%path%';
SQL
  log "$(wc -l < /run/immich-path-fix.sql) UPDATE statements generated"
  { echo 'BEGIN;'; cat /run/immich-path-fix.sql; echo 'COMMIT;'; } | runuser -u postgres -- "$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -d immich
  rm -f /run/immich-path-fix.sql
  cnt=$(pgsql -d immich -c "select count(*) from public.$tbl where left(\"originalPath\", length('$new')+1) <> '$new/'")
  log "assets whose originalPath is NOT under $new after the rewrite: $cnt (expect 0)"
  # spot check: do 50 random original files exist where the DB now says?
  local f ok=0 tot=0
  while IFS= read -r f; do tot=$((tot + 1)); [ -e "$f" ] && ok=$((ok + 1)); done < <(pgsql -d immich -c "select \"originalPath\" from public.$tbl order by random() limit 50")
  log "spot check: $ok of $tot sampled originals exist on disk (expect all; if 0, IMMICH_OLD_PREFIX was probably detected wrong: re-restore with FORCE=1 pg-restore and set IMMICH_OLD_PREFIX)"
  # Immich refuses to start ("inconsistent media location") until its stored MediaLocation matches.
  [ "$DRY_RUN" = 1 ] || pgsql -d immich -c "update system_metadata set value = jsonb_build_object('location', '$new') where key = 'MediaLocation'" >/dev/null
  log "system_metadata MediaLocation -> $new"
  mark_done immich-paths
}

# ------------------------------------------------------------------ Notesnook Mongo
mongo_exec() { podman exec notesnook-db "$@"; }
mongo_sh() { mongo_exec mongosh --quiet --eval "$1"; }
mongo_image() { podman inspect notesnook-db --format '{{.ImageName}}' 2>/dev/null || systemctl cat podman-notesnook-db.service | grep -o 'docker.io/library/mongo[^ ]*' | head -1; }

mongo_start_and_init() {
  run systemctl start podman-network-notesnook.service
  run systemctl start podman-notesnook-db.service
  wait_for "mongod" 120 podman exec notesnook-db mongosh --quiet --eval 'db.hello().ok'
  if ! mongo_sh 'try { rs.status().ok } catch (e) { 0 }' | grep -q '^1'; then
    log "initiating replica set rs0 (member notesnook-db:27017)"
    mongo_sh 'rs.initiate({_id: "rs0", members: [{_id: 0, host: "notesnook-db:27017"}]}).ok' >/dev/null
  fi
  wait_for "primary" 90 bash -c "podman exec notesnook-db mongosh --quiet --eval 'db.hello().isWritablePrimary' | grep -q true"
}

mongo_counts() {
  local db
  for db in ${NOTESNOOK_DBS:-notesnook identity}; do
    log "mongo $db: $(mongo_sh "const d=db.getSiblingDB('$db'); d.getCollectionNames().map(c=>c+'='+d.getCollection(c).countDocuments({})).join(' ')")"
  done
}

step_notesnook_mongo() {
  is_done notesnook-mongo && { log "done earlier (FORCE=1 to redo; it uses --drop on the restored dbs)"; return 0; }
  [ -s "$MONGO_ARCHIVE" ] || die "$MONGO_ARCHIVE missing (fallback: --step notesnook-mongo-raw)"
  svc_stop "${NOTESNOOK_UNITS[@]}"
  mongo_start_and_init
  local nsargs=() d
  for d in ${NOTESNOOK_DBS:-notesnook identity}; do nsargs+=("--nsInclude=$d.*"); done
  log "mongorestore ${nsargs[*]} (from the archive; only the app databases)"
  if mongo_exec sh -c 'command -v mongorestore' >/dev/null 2>&1; then
    [ "$DRY_RUN" = 1 ] || podman exec -i notesnook-db mongorestore --quiet --archive --gzip --drop "${nsargs[@]}" < "$MONGO_ARCHIVE"
  else
    [ "$DRY_RUN" = 1 ] || podman run --rm -i --network notesnook "$(mongo_image)" mongorestore --quiet \
      --uri 'mongodb://notesnook-db:27017/?replicaSet=rs0' --archive --gzip --drop "${nsargs[@]}" < "$MONGO_ARCHIVE"
  fi
  [ "$DRY_RUN" = 1 ] || mongo_counts
  log "expected: notesnook ~703 docs total, identity ~10 docs total"
  mark_done notesnook-mongo
}

# Fallback only: use the raw (staged) data dir. Resets the replica set config by dropping `local`.
step_notesnook_mongo_raw() {
  need_stage notesnook-mongo
  svc_stop "${NOTESNOOK_UNITS[@]}"
  if [ -n "$(find "$MONGO_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ] && [ "${CONFIRM:-0}" != 1 ]; then
    die "$MONGO_DIR is not empty; CONFIRM=1 to rsync --delete the raw copy over it"
  fi
  local img; img=$(mongo_image); [ -n "$img" ] || img=$(systemctl cat podman-notesnook-db.service | grep -o 'docker.io/library/mongo[^ ]*' | head -1)
  copy_tree "$(stage notesnook-mongo)" "$MONGO_DIR" "999:999" --delete
  run podman run --rm --entrypoint sh -v "$MONGO_DIR:/data/db" "$img" -c \
    'mongod --dbpath /data/db --fork --logpath /tmp/m.log --bind_ip 127.0.0.1 --port 27099 >/dev/null && mongosh --quiet --port 27099 --eval "db.getSiblingDB(\"local\").dropDatabase()" && mongod --dbpath /data/db --shutdown'
  run chown -R 999:999 "$MONGO_DIR"
  mongo_start_and_init
  [ "$DRY_RUN" = 1 ] || mongo_counts
  mark_done notesnook-mongo
}

# ------------------------------------------------------------------ start and status
step_start_apps() {
  run systemd-tmpfiles --create || warn "tmpfiles errors"
  svc_start postgresql.service
  unit_exists postgresql-passwords.service && svc_start postgresql-passwords.service
  local ro=0; music_bind_active && ro=1
  if [ "$ro" = 1 ]; then
    warn "music bind (old pool, read-only) is ACTIVE: NOT starting library writers/reapers: ${LIBRARY_WRITERS[*]}"
  fi
  svc_start podman-network-homelab.service podman-network-notesnook.service
  svc_start podman-authentik-server podman-authentik-worker
  svc_start podman-notesnook-db podman-notesnook-garage podman-notesnook-identity podman-notesnook-sync podman-notesnook-sse podman-notesnook-monograph
  svc_start podman-vaultwarden
  svc_start immich-machine-learning.service immich-server.service
  svc_start flaresolverr.service navidrome.service podman-octo-yt-dlp-shim podman-bgutil-provider podman-lucida-solver podman-octo-sonic podman-qui
  svc_start qbittorrent.service slskd.service podman-seedboxapi sftpgo.service
  if [ "$ro" = 0 ]; then
    svc_start podman-cellarr podman-cellarr-sidecar podman-lidarr-downloader podman-octo
    svc_start beets-import.timer seed-reaper.timer qbit-stalled-reaper.timer qbit-dead-pruner.timer qbit-protected-forcestart.timer lidarr-slskd-stale-reaper.timer soulseek-cleanup.timer
  fi
  sleep 10
  step_status
}

step_status() {
  zpool list -H -o name,size,alloc,health 2>/dev/null | sed 's/^/pool: /'
  local m; for m in /tank /tank/media /tank/apps /tank/backups /tank/migration-staging /oldtank/extra /srv/apps /var/lib/postgresql /srv/scratch; do
    findmnt -rn -M "$m" >/dev/null 2>&1 && echo "mounted: $m" || echo "NOT mounted: $m"
  done
  music_bind_active && echo "music: OLD pool bind (read-only) active" || echo "music: real directory"
  unit_active "$MUSIC_UNIT.service" && echo "music rsync: running" || echo "music rsync: not running"
  ls "$STATE" 2>/dev/null | sed 's/^/done: /'
  local u; for u in postgresql immich-server podman-vaultwarden podman-authentik-server podman-notesnook-db podman-notesnook-sync navidrome qbittorrent slskd podman-cellarr podman-octo podman-qui caddy; do
    printf '%-28s %s\n' "$u" "$(systemctl is-active "$u.service" 2>/dev/null || true)"
  done
  systemctl --failed --no-legend 2>/dev/null | sed 's/^/FAILED: /' || true
}

# ----------------------------------------------------------------------------- dispatcher
STEPS=(
  "preflight|checks (root, tools, units, pools visible)"
  "pool-new|import newtank as tank (old-pool clash handled), keys, mountpoint, datasets, directories"
  "pool-old|import the old pool READ-ONLY as oldtank under /oldtank, load key, mount"
  "stop-apps|stop every app unit (postgres, caddy stay up)"
  "music-bind|bind old music read-only over the library path; real dir at /mnt/tank-media-real"
  "music-rsync-start|start the background resumable copy (systemd unit restore-music-rsync)"
  "music-rsync-status|progress of the music copy"
  "place-vaultwarden|staging -> /srv/apps/vaultwarden"
  "place-notesnook-files|garage meta/data + identity keys -> /tank/apps/notesnook"
  "place-navidrome|staging -> /srv/apps/navidrome/data"
  "place-cellarr|cellarr data, sidecar, lidarr-downloader, applemusic state -> /srv/apps/cellarr"
  "place-octo|staging -> /srv/apps/octo/config"
  "place-qui|staging -> /srv/apps/qui"
  "place-qbittorrent|categories.json + BT_backup into the module's profile layout"
  "place-slskd|staging -> /srv/apps/slskd (old slskd.yml parked)"
  "place-beets|staging -> /tank/apps/beets"
  "place-seedboxapi|staging -> /tank/apps/seedboxapi"
  "place-immich|thumbs + encoded-video -> NVMe cache, chown library, .immich markers"
  "place-all|all place-* steps"
  "pg-restore|restore immich, vaultwarden, authentik dumps into native PostgreSQL"
  "immich-paths|rewrite the old media prefix inside the immich DB"
  "notesnook-mongo|fresh replica set + mongorestore from the archive"
  "notesnook-mongo-raw|FALLBACK: use the raw staged mongo dir (CONFIRM=1 if the dir is not empty)"
  "start-apps|start everything (library writers stay off while the music bind is active)"
  "status|overview"
  "music-cutover|LATER: final rsync --delete-after, drop the bind, start all apps"
  "rename-old-pool|OPTIONAL: rename the old pool on disk so boot import of 'tank' is unambiguous (CONFIRM=1)"
)
ALL_ORDER=(preflight pool-new pool-old stop-apps music-bind music-rsync-start place-all pg-restore immich-paths notesnook-mongo start-apps)

usage() {
  echo "usage: $0 [--dry-run] [--force] (--all | --list | --step name[,name...] [--step name ...])"
  echo "env: DRY_RUN=1 FORCE=1 CONFIRM=1 IMMICH_OLD_PREFIX= PG_BIN= NAVIDROME_COPY_CACHE=1 QBIT_BT_BACKUP=1|0 SKIP_SPACE_CHECK=1"
  echo; echo "steps (--all runs, in order: ${ALL_ORDER[*]}):"
  local s; for s in "${STEPS[@]}"; do printf '  %-24s %s\n' "${s%%|*}" "${s#*|}"; done
}

main() {
  local todo=() a
  [ $# -gt 0 ] || { usage; exit 2; }
  while [ $# -gt 0 ]; do
    case $1 in
      --list|--help|-h) usage; exit 0 ;;
      --all) todo+=("${ALL_ORDER[@]}") ;;
      --step) shift; IFS=',' read -r -a a <<< "${1:?--step needs a name}"; todo+=("${a[@]}") ;;
      --dry-run) DRY_RUN=1 ;;
      --force) FORCE=1 ;;
      *) usage; exit 2 ;;
    esac
    shift
  done
  [ "$(id -u)" = 0 ] || die "run as root"
  mkdir -p "$(dirname "$LOG")" "$STATE"
  exec > >(tee -a "$LOG") 2>&1
  local s fn
  for s in "${todo[@]}"; do
    fn="step_${s//-/_}"
    declare -F "$fn" >/dev/null || die "unknown step '$s' (see --list)"
  done
  for s in "${todo[@]}"; do
    CUR_STEP=$s
    fn="step_${s//-/_}"
    log "==== begin (DRY_RUN=$DRY_RUN FORCE=$FORCE)"
    "$fn"
    log "==== end"
  done
}
main "$@"
