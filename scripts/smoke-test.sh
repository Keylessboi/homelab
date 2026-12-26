#!/usr/bin/env bash
# End-to-end smoke test for awesomemediaserver. Run ON the server, as root:
#
#   sudo scripts/smoke-test.sh [--vpn-killswitch] [--only sys,net,apps,vpn,timers,backup,gaming,rea,rauthy,fcc,mornye,parity]
#                              [--report PATH] [--no-color] [--scheduled] [--results PATH] [-h]
#
# One line per check: PASS / FAIL / WARN / SKIP, name, short detail. Summary at the end,
# exit status 1 if any FAIL, and a markdown report in /root/smoke-test-<date>.md.
#
# Secrets are read from /run/secrets (sops-nix rendered, see secrets/README.md). They are
# only passed to curl through its stdin config (never argv), never echoed, and every output
# line is scrubbed of any secret value this script loaded. Public IPs are masked.
#
# Where a check cannot be made concrete from the repo it is a WARN with a TODO. Hostnames,
# ports, unit and namespace names come from modules/ (file named in each section header).
# Optional env overrides: SMOKE_DOMAIN, SMOKE_NS, SMOKE_NS_ADDR, SMOKE_WEBDAV_USER,
# SMOKE_WEBDAV_PASS_FILE.
#
# --scheduled is the light mode run by homelab-smoke-scheduled.timer (modules/base/smoke-scheduled.nix):
# no kill-switch, no third-party AirVPN lookups, SMART queries never wake a stopped disk, report in
# /var/lib/homelab-smoke. --results PATH writes one JSON object per check (name, status, detail, section)
# for the watcher (homelab-log-watcher --smoke), which files issues for FAIL and WARN.
#
# Read-only except: --vpn-killswitch (takes the VPN link down for about a minute). Normal
# runs only send GET/PROPFIND/ping requests, plus a POST of the cellarr download-client test
# and Immich metadata search (both read-only in effect). Requests are few on purpose: they
# come from 127.0.0.1, which CrowdSec does not whitelist (see docs/testing.md).
set -uo pipefail
export LC_ALL=C

# ----------------------------------------------------------------------------- config
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=${SMOKE_REPO_DIR:-$(dirname "$SCRIPT_DIR")}
DOMAIN=${SMOKE_DOMAIN:-sandstorm.chat}                 # modules/apps/default.nix
NS=${SMOKE_NS:-airvpn}                                 # modules/apps/music/vpn.nix
NS_ADDR=${SMOKE_NS_ADDR:-192.168.15.1}                 # VPN-Confinement default namespaceAddress
SOPS_KEY=/var/lib/sops-nix/key.txt                     # modules/base/secrets.nix
LUKS_DEV=/dev/disk/by-partlabel/disk-nvme-luks         # hosts/*/disko.nix
ARC_MAX=8589934592                                     # modules/base/zfs.nix (8 GiB)
LAN_TCP_EXPECTED="22 80 443"                           # modules/base/networking.nix
FW_ONLY_TCP="4533 8191 9100 9134"                      # listen on 0.0.0.0 but firewall-closed on the LAN
GAMING_TCP="47984 47989 48010"                         # Wolf/Moonlight, open on en* only (modules/apps/gaming.nix)
# Loopback-only app ports (must NOT listen on a wildcard address)
LOOPBACK_PORTS="2283 8222 9000 9443 9300 9301 5274 7476 8686 8090 8091 5264 8264 7264 3000 3900 5432 2019 18443 18444 18445 18446 18447 18450 18451 18452 8082 7010"
# Hostnames: rateLimitedHosts default (modules/apps/security.nix); also read live from Caddy.
STATIC_HOSTS="immich vaultwarden authentik navidrome lidarr octo qui dash notesnook-api notesnook-auth notesnook-events notesnook-mono notesnook-files files claude-proxy"
AUTH_HOSTS="lidarr navidrome qui octo dash claude-proxy"                 # protectedSite users (forward auth)
# Containers (podman-<name>.service); optional custom ones in custom-containers.nix are off.
CONTAINERS="vaultwarden authentik-server authentik-worker notesnook-db notesnook-garage notesnook-identity notesnook-sync notesnook-sse notesnook-monograph cellarr cellarr-sidecar lidarr-downloader lucida-solver octo octo-sonic octo-yt-dlp-shim bgutil-provider qui"
NATIVE_UNITS="homelab-dashboard postgresql redis-immich immich-server immich-machine-learning navidrome sftpgo flaresolverr qbittorrent slskd prowlarr caddy crowdsec crowdsec-firewall-bouncer airvpn tailscaled smartd prometheus-node-exporter prometheus-zfs-exporter"

DO_KILLSWITCH=0; ONLY=""; REPORT=""; COLOR=1; SCHEDULED=0; RESULTS=""
ORIG_ARGS=("$@")  # the parse loop below shifts "$@" away; keep a copy for the nix-shell re-exec
while (( $# )); do
  case $1 in
    --vpn-killswitch) DO_KILLSWITCH=1 ;;
    --only) ONLY=${2:-}; shift ;;
    --report) REPORT=${2:-}; shift ;;
    --no-color) COLOR=0 ;;
    --scheduled) SCHEDULED=1 ;;
    --results) RESULTS=${2:-}; shift ;;
    -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
[[ -t 1 ]] || COLOR=0
(( EUID == 0 )) || { echo "run as root (sudo $0)" >&2; exit 2; }
set +x
(( SCHEDULED && DO_KILLSWITCH )) && { echo "--scheduled never runs the kill-switch test" >&2; exit 2; }

# --------------------------------------------------- tools: re-exec under nix shell if needed
if [[ -z ${SMOKE_BOOTSTRAPPED:-} ]] && command -v nix >/dev/null 2>&1; then
  missing=()
  command -v jq      >/dev/null 2>&1 || missing+=(nixpkgs#jq)
  command -v zstd    >/dev/null 2>&1 || missing+=(nixpkgs#zstd)
  command -v openssl >/dev/null 2>&1 || missing+=(nixpkgs#openssl)
  command -v wg      >/dev/null 2>&1 || missing+=(nixpkgs#wireguard-tools)
  command -v sg_turs >/dev/null 2>&1 || missing+=(nixpkgs#sg3_utils)
  if (( ${#missing[@]} )); then
    echo "missing tools, re-running under: nix shell ${missing[*]}"
    SMOKE_BOOTSTRAPPED=1 exec nix shell "${missing[@]}" --command bash "$0" "${ORIG_ARGS[@]}"
  fi
fi
command -v jq >/dev/null 2>&1 || { echo "jq is required (install it or have nix available)" >&2; exit 2; }
have() { command -v "$1" >/dev/null 2>&1; }

TMP=$(mktemp -d /run/smoke-test.XXXXXX 2>/dev/null || mktemp -d); chmod 700 "$TMP"
KS_ACTIVE=""; KS_WG=""; KS_ROUTES=""
cleanup() {
  if [[ -n $KS_ACTIVE ]]; then   # never leave the VPN link down
    ip -n "$NS" link set "$KS_WG" up 2>/dev/null
    while read -r r; do [[ -n $r ]] && ip -n "$NS" route replace $r 2>/dev/null; done <<<"$KS_ROUTES"
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# ----------------------------------------------------------------------------- output
NPASS=0; NFAIL=0; NWARN=0; NSKIP=0
R_ST=(); R_NAME=(); R_DET=(); R_SEC=()
SEEN=()            # secret values loaded, scrubbed from all output
CUR_SEC=""
c() { (( COLOR )) && printf '\033[%sm' "$1"; }
scrub() {
  local s=$1 v
  for v in "${SEEN[@]}"; do [[ -n $v ]] && s=${s//"$v"/***}; done
  printf '%s' "$s"
}
emit() {  # emit STATUS NAME DETAIL
  local st=$1 name=$2 det; det=$(scrub "${3:-}"); det=${det//$'\n'/ }
  case $st in PASS) ((NPASS++)); col=32;; FAIL) ((NFAIL++)); col=31;; WARN) ((NWARN++)); col=33;; *) ((NSKIP++)); col=36;; esac
  R_ST+=("$st"); R_NAME+=("$name"); R_DET+=("$det"); R_SEC+=("$CUR_SEC")
  c "$col"; printf '%-4s' "$st"; c 0; printf ' %-26s %s\n' "$name" "$det"
}
pass() { emit PASS "$@"; }; MIG=0; systemctl cat music-migration-mounts.service >/dev/null 2>&1 && MIG=1   # homelab.music.migration.active
MIG_OFF_RE='^(ctr\.(cellarr|cellarr-sidecar|lidarr-downloader)|cellarr\..*|beets\..*|navidrome\.songs|(timer|log)\.(seed-reaper|soulseek-cleanup|qbit-stalled-reaper|qbit-dead-pruner|qbit-protected-forcestart|lidarr-slskd-stale-reaper|lidarr-search-sniper|beets-import))$'
# During the music migration the library writers/stack are off by design: report them as WARN "off by design"
# (never an issue), not FAIL; warn() does the same so e.g. cellarr.health HTTP 000 or old reaper log lines are not filed.
fail() { if (( MIG )) && [[ $1 =~ $MIG_OFF_RE ]]; then emit WARN "$1" "off by design during music migration: ${*:2}"; else emit FAIL "$@"; fi; }; warn() { if (( MIG )) && [[ $1 =~ $MIG_OFF_RE ]]; then emit WARN "$1" "off by design during music migration: ${*:2}"; else emit WARN "$@"; fi; }; skip() { emit SKIP "$@"; }
hdr() { CUR_SEC=$1; printf '\n'; c 1; printf '== %s ==\n' "$1"; c 0; }
want() { [[ -z $ONLY ]] || [[ ,$ONLY, == *,$1,* ]]; }

mask_ip() { sed -E 's/^([0-9]+)\.[0-9]+\.[0-9]+\.[0-9]+$/\1.x.x.x/' <<<"$1"; }
sd() { systemctl show -p "$2" --value "$1" 2>/dev/null; }          # sd UNIT PROPERTY
epoch() { date -d "$1" +%s 2>/dev/null; }
now=$(date +%s)
human_age() { local s=$1; if (( s < 120 )); then echo "${s}s"; elif (( s < 7200 )); then echo "$((s/60))m"; elif (( s < 172800 )); then echo "$((s/3600))h"; else echo "$((s/86400))d"; fi; }

# secrets: getsec VAR group KEY   (value goes into $VAR only, never printed)
getsec() {
  local var=$1 g=$2 k=$3 f=/run/secrets/$2/$3 v=""
  if [[ -r $f ]]; then v=$(<"$f")
  elif have sops && [[ -r $SOPS_KEY && -r $REPO_DIR/secrets/secrets.yaml ]]; then
    v=$(SOPS_AGE_KEY_FILE=$SOPS_KEY sops -d --extract "[\"$g\"][\"$k\"]" "$REPO_DIR/secrets/secrets.yaml" 2>/dev/null)
  fi
  printf -v "$var" '%s' "$v"
  (( ${#v} >= 6 )) && SEEN+=("$v")
  [[ -n $v ]]
}
cq() { local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; printf '%s' "$s"; }   # curl-config quoting

# hc OUTFILE URL [CURL-CONFIG-LINES] [curl args...]  -> prints HTTP code (000 on failure).
# URL and secret-bearing config lines go through stdin (-K -), never argv.
hc() {
  local out=$1 url=$2 extra=${3:-}
  if (( $# >= 3 )); then shift 3; else shift $#; fi
  printf 'url = "%s"\n%s\n' "$url" "$extra" | curl -sS -K - -o "$out" -w '%{http_code}' \
    --max-time "${HC_TIMEOUT:-20}" "$@" 2>"$TMP/curl.err" || true
}
B=$TMP/body
hdrs() { tr -d '\r' <"$TMP/h" 2>/dev/null; }
loc() { hdrs | awk 'tolower($1)=="location:"{print $2; exit}'; }

# container helpers
cip() { podman inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$v.IPAddress}} {{end}}' "$1" 2>/dev/null | awk '{print $1}'; }
cstate() { podman inspect -f '{{.State.Status}} {{.RestartCount}}' "$1" 2>/dev/null; }

# postgres helper (peer auth as postgres)
PSQL=""
find_psql() {
  have psql && { PSQL=$(command -v psql); return; }
  local pid exe; pid=$(sd postgresql MainPID)
  [[ -n $pid && $pid != 0 ]] && exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null) && [[ -x $(dirname "$exe")/psql ]] && PSQL=$(dirname "$exe")/psql
}
pq() { runuser -u postgres -- "$PSQL" -X -d "$1" -tAc "$2" 2>/dev/null; }   # pq DB SQL

# timer helper: timer_check NAME UNIT MAX_AGE_SECONDS
timer_check() {
  local name=$1 unit=$2 max=$3 en act res last age
  en=$(systemctl is-enabled "$unit.timer" 2>/dev/null); act=$(systemctl is-active "$unit.timer" 2>/dev/null)
  if [[ $act != active ]]; then fail "$name" "$unit.timer is ${act:-missing} (enabled: ${en:-no})"; return; fi
  # A run in progress is fresh: its exit timestamp is still the previous run's (e.g. right after a gaming pause).
  if [[ $(sd "$unit.service" ActiveState) == activating ]]; then
    last=$(sd "$unit.service" ExecMainStartTimestamp); age=$(( now - $(epoch "$last" || echo "$now") ))
    pass "$name" "timer active, run in progress (started $(human_age $age) ago)"; return
  fi
  res=$(sd "$unit.service" Result)
  last=$(sd "$unit.service" ExecMainExitTimestamp)
  [[ -z $last ]] && last=$(sd "$unit.service" InactiveEnterTimestamp)
  # After a reboot systemd has forgotten the previous runs: take the last one from the journal (PID 1's
  # "Deactivated successfully" / "Failed with result" messages, across boots).
  # A run killed by the shutdown of a previous boot ("Failed with result 'signal'", e.g. the nightly update's
  # kernel reboot) was interrupted, not failed: the timer runs it again in this boot.
  if [[ -z $last ]]; then
    local jl jts jmid jboot jmsg cur_boot
    jl=$(journalctl -q --no-pager -n 1 -o export _PID=1 UNIT="$unit.service" \
           MESSAGE_ID=7ad2d189f7e94e70a38c781354912448 MESSAGE_ID=d9b373ed55a64feb8242e02dbe79a49c 2>/dev/null \
         | grep -aE '^(__REALTIME_TIMESTAMP|MESSAGE_ID|_BOOT_ID|MESSAGE)=')
    jts=$(sed -n 's/^__REALTIME_TIMESTAMP=//p' <<<"$jl"); jmid=$(sed -n 's/^MESSAGE_ID=//p' <<<"$jl")
    jboot=$(sed -n 's/^_BOOT_ID=//p' <<<"$jl"); jmsg=$(sed -n 's/^MESSAGE=//p' <<<"$jl")
    cur_boot=$(tr -d '-' </proc/sys/kernel/random/boot_id 2>/dev/null)
    if [[ -n $jts ]]; then
      last="@$(( jts / 1000000 ))"
      if [[ $jmid == d9b373ed55a64feb8242e02dbe79a49c ]]; then
        res=failed
        if [[ $jmsg == *"'signal'"* && -n $jboot && $jboot != "$cur_boot" ]]; then
          local bend
          bend=$(journalctl --list-boots -o json 2>/dev/null | jq -r --arg b "$jboot" '.[] | select(.boot_id == $b) | .last_entry' 2>/dev/null)
          # killed within the last 5 min of that boot = by its shutdown
          [[ $bend =~ ^[0-9]+$ ]] && (( bend - jts <= 300000000 )) && res=interrupted
        fi
      else res=success; fi
    fi
  fi
  if [[ $res == interrupted ]]; then
    pass "$name" "timer active, last run was interrupted by the reboot $(human_age $(( now - ${last#@} ))) ago; the timer runs it again"
    return
  fi
  if [[ $res != success && $res != exec-condition && -n $res ]]; then fail "$name" "last run result: $res"; return; fi
  if [[ -z $last ]]; then warn "$name" "timer active but service never ran yet (next: $(sd "$unit.timer" NextElapseUSecRealtime))"; return; fi
  age=$(( now - $(epoch "$last" || echo "$now") ))
  if (( age > max )); then warn "$name" "last run $(human_age $age) ago (expected within $(human_age $max))"
  else pass "$name" "timer active, last run $(human_age $age) ago, result ${res:-success}"; fi
}

# The scheduled smoke test (modules/base/smoke-scheduled.nix) must really have run lately; a skipped run
# (owner gaming) does not count. Stamp /var/lib/homelab-smoke/last-start is written when a run begins.
smoke_fresh() {
  local act res st age
  systemctl cat homelab-smoke-scheduled.timer >/dev/null 2>&1 || { fail timer.smoke-scheduled "homelab-smoke-scheduled.timer not defined (modules/base/smoke-scheduled.nix)"; return; }
  act=$(systemctl is-active homelab-smoke-scheduled.timer 2>/dev/null); res=$(sd homelab-smoke-scheduled.service Result)
  [[ $act == active ]] || { fail timer.smoke-scheduled "timer is ${act:-missing}"; return; }
  [[ $res == success || -z $res ]] || { fail timer.smoke-scheduled "last service result: $res"; return; }
  st=$(cat /var/lib/homelab-smoke/last-start 2>/dev/null)
  if [[ ! $st =~ ^[0-9]+$ ]]; then
    (( SCHEDULED )) && pass timer.smoke-scheduled "first run in progress" || warn timer.smoke-scheduled "timer active but no scheduled run has happened yet"; return
  fi
  age=$(( now - st ))
  if (( age <= 50400 )); then pass timer.smoke-scheduled "timer active, last real run $(human_age $age) ago"
  elif [[ $(homelab-gaming-mode status 2>/dev/null) == *'"active": true'* ]]; then pass timer.smoke-scheduled "last real run $(human_age $age) ago (owner is gaming, runs are deferred)"
  else warn timer.smoke-scheduled "last real run $(human_age $age) ago (expected within 14h; skipped while gaming)"; fi
}

# Nightly automatic updates (modules/base/updates.nix, docs/updates.md): the job must have run lately, the owner
# must hear about major jumps that were not applied, and a rollback must not go unnoticed.
update_checks() {
  local U=/var/lib/homelab-updates act st lr age out n armed
  systemctl cat homelab-updates.timer >/dev/null 2>&1 || { skip update.last-run "homelab.updates is not enabled"; return; }
  act=$(systemctl is-active homelab-updates.timer 2>/dev/null)
  [[ $act == active ]] || { fail update.last-run "homelab-updates.timer is ${act:-missing}"; return; }
  lr=$(cat $U/last-run 2>/dev/null); out=${lr#* }; st=${lr%% *}
  if [[ ! $st =~ ^[0-9]+$ ]]; then
    armed=$(date -d "$(sd homelab-updates.timer ActiveEnterTimestamp)" +%s 2>/dev/null || echo "$now")
    if (( now - armed < 172800 )); then pass update.last-run "armed, the first nightly update run is due in the next maintenance window"
    else warn update.last-run "the nightly update never ran in $(human_age $((now - armed))) (journalctl -u homelab-updates)"; fi
  elif [[ $out == failed* ]]; then warn update.last-run "the last update run FAILED $(human_age $((now - st))) ago: ${out:0:200} (journalctl -u homelab-updates)"
  else
    age=$(( now - $(cat $U/last-ok 2>/dev/null || echo "$st") ))
    if (( age <= 172800 )); then pass update.last-run "last update run $(human_age $age) ago: ${out:0:80}"
    elif [[ $(homelab-gaming-mode status 2>/dev/null) == *'"active": true'* ]]; then pass update.last-run "last update run $(human_age $age) ago (owner is gaming, runs are deferred)"
    else warn update.last-run "no update run for $(human_age $age) (expected nightly; skipped while gaming or outside the window; journalctl -u homelab-updates)"; fi
  fi
  if [[ -s $REPO_DIR/update/flagged.txt ]]; then
    n=$(wc -l < "$REPO_DIR/update/flagged.txt")
    warn update.flagged "$n image(s) have a newer major/minor track that was NOT applied (owner decides): $(cut -d: -f1 "$REPO_DIR/update/flagged.txt" | sed 's#^[a-z.]*/##' | sort -u | paste -sd' ' | cut -c1-200)"
  else pass update.flagged "no image has a pending major jump"; fi
  local rb; rb=$(ls -t $U/rollback-*.txt 2>/dev/null | grep -v '\.issue$' | head -1)
  if [[ -n $rb ]] && (( now - $(stat -c %Y "$rb") < 259200 )); then
    warn update.rollback "an update was rolled back $(human_age $((now - $(stat -c %Y "$rb")))) ago (report: $rb); updates are paused for 3 days"
  else pass update.rollback "no automatic rollback in the last 3 days"; fi
}

# newest snapshot age of a dataset (seconds), empty if none
snap_age() {
  local t; t=$(zfs list -H -p -t snapshot -d 1 -o creation -s creation "$1" 2>/dev/null | tail -1)
  [[ -n $t ]] && echo $(( now - t ))
}

# ============================================================================ SYSTEM
# Every SCSI/SAS disk that holds pool data (pool member or ZFS label) must answer TEST UNIT READY.
# A stopped one does not start by itself and makes its pool's import fail (2026-12-12). Only the
# disks homelab-spindown-idle stopped on purpose (no ZFS label) may be stopped.
disks_ready() {
  have sg_turs || { warn disk.ready "sg_turs (sg3_utils) not available, readiness not checked"; return; }
  local sys name members stopped bad=() idle=() n=0
  members=$(zpool status -P 2>/dev/null | grep -oE '/dev/[^[:space:]]+' | while read -r p; do
    lsblk -s -n -l -o NAME,TYPE "$(readlink -f "$p")" 2>/dev/null | awk '$2=="disk"{print $1}'; done | sort -u)
  stopped=$(cat /run/homelab-spindown/stopped 2>/dev/null)
  for sys in /sys/block/sd*; do
    [[ -e $sys/device/inquiry ]] || continue
    name=${sys##*/}; n=$((n + 1))
    sg_turs "/dev/$name" >/dev/null 2>&1 && continue
    if grep -qx "$name" <<<"$members" || lsblk -n -l -o FSTYPE "/dev/$name" 2>/dev/null | grep -qx zfs_member \
       || ! grep -qx "$name" <<<"$stopped"; then bad+=("$name"); else idle+=("$name"); fi
  done
  if (( ${#bad[@]} )); then
    fail disk.ready "${#bad[@]} of $n SCSI disks NOT READY (stopped) that hold pool data or were not stopped on purpose: ${bad[*]}; start: sg_start --start /dev/<disk> (homelab-disks-ready.service)"
  else pass disk.ready "$n SCSI disks ready${idle:+, ${#idle[@]} stopped on purpose by homelab-spindown-idle (no ZFS label): ${idle[*]}}"; fi
}
sec_system() {
  hdr "System (modules/base)"
  local st; st=$(systemctl is-system-running 2>/dev/null)
  case $st in
    running) pass sys.boot "system running, up $(awk '{d=int($1/86400);h=int($1%86400/3600);m=int($1%3600/60);printf "%dd %dh %dm",d,h,m}' /proc/uptime)" ;;
    degraded) warn sys.boot "state degraded (see sys.failed)" ;;
    *) warn sys.boot "state ${st:-unknown}" ;;
  esac
  local failed; failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | paste -sd' ')
  [[ -z $failed ]] && pass sys.failed "no failed units" || fail sys.failed "$failed"

  # survives-reboot checks
  local oc; oc=$(journalctl -b --no-pager 2>/dev/null | grep -ci 'ordering cycle')
  (( oc == 0 )) && pass boot.no-ordering-cycle "no 'ordering cycle' lines in this boot's journal" || fail boot.no-ordering-cycle "$oc ordering-cycle lines in journalctl -b (a unit was dropped; tank may not mount at boot)"
  local unm; unm=$(zfs get -H -r -t filesystem -o name,value mounted tank 2>/dev/null | awk -v OFS=' ' '$2=="no"{print $1}' | while read -r d; do [[ $(zfs get -H -o value canmount "$d") == on && $(zfs get -H -o value mountpoint "$d") != none ]] && echo "$d"; done | paste -sd' ')
  [[ -z $unm ]] && pass boot.tank-mounted "all mountable tank datasets mounted" || fail boot.tank-mounted "not mounted: $unm"
  if systemctl cat music-migration-mounts.service >/dev/null 2>&1; then
    local mu m_bad=""
    for mu in music-migration-mounts music-migration-transcode; do
      [[ $(systemctl is-active "$mu") == active || ( $mu == music-migration-transcode && -e /var/lib/music-migration/transcode-complete ) || $(systemctl show "$mu" -p Result --value) == success && $(systemctl is-active "$mu") == inactive && $mu == music-migration-mounts ]] || m_bad+=" $mu($(systemctl is-active "$mu"))"
    done
    [[ -z $m_bad ]] && pass boot.migration "music migration units active (or rsync finished)" || fail boot.migration "migration is declared active but:$m_bad"
  else skip boot.migration "migration units not declared (homelab.music.migration.active = false)"; fi

  if [[ $(readlink -f /run/booted-system/kernel) != "$(readlink -f /run/current-system/kernel)" ]]; then
    # a kernel from a verified automatic update is rebooted into inside the next maintenance window (homelab-update-verify reboot)
    if [[ $(cut -d' ' -f1 /var/lib/homelab-updates/last-result 2>/dev/null) == ok ]] && (( now - $(stat -c %Y /run/current-system 2>/dev/null || echo 0) < 129600 )); then
      warn sys.reboot "kernel changed since boot: off by design, the automatic reboot happens in the maintenance window (docs/updates.md)"
    else warn sys.reboot "kernel changed since boot: reboot pending (needs TPM unlock to work, see sys.luks; automatic reboot skipped or off: docs/updates.md)"; fi
  else pass sys.reboot "running kernel matches current system ($(nixos-version 2>/dev/null | cut -d' ' -f1))"; fi

  # sops-nix
  if [[ -r $SOPS_KEY ]] && [[ $(stat -c %a "$SOPS_KEY") == 400 || $(stat -c %a "$SOPS_KEY") == 600 ]]; then
    n=$(find -L /run/secrets/ -type f 2>/dev/null | wc -l); r=$(find -L /run/secrets/rendered/ -type f -size +0 2>/dev/null | wc -l)
    (( n > 0 && r > 0 )) && pass sys.sops "host age key present (mode $(stat -c %a "$SOPS_KEY")), $n secret files, $r rendered templates" \
                         || fail sys.sops "/run/secrets empty ($n files, $r rendered): sops-install-secrets failed?"
  else fail sys.sops "$SOPS_KEY missing or unreadable"; fi

  # ---- ZFS
  have zpool || { fail zfs.tools "zpool not found"; return; }
  disks_ready
  local p h
  for p in rpool tank; do
    h=$(zpool list -H -o health "$p" 2>/dev/null)
    if [[ $h == ONLINE ]]; then
      local out; out=$(zpool status "$p" | awk '/^config:/{c=1;next} /^errors:/{c=0;e=$0} c&&NF==5&&$1!="NAME"&&($3!=0||$4!=0||$5!=0){b=b" "$1} END{print (b?"bad:" b:"") "|" e}')
      if [[ ${out%%|*} == "" && $out == *"No known data errors"* ]]; then pass "zfs.$p" "ONLINE, no read/write/checksum errors, no known data errors"
      else fail "zfs.$p" "ONLINE but errors: ${out}"; fi
    else fail "zfs.$p" "health: ${h:-pool missing/not imported}"; fi
  done
  zpool status -x 2>/dev/null | grep -q 'all pools are healthy' && pass zfs.status-x "zpool status -x: all pools healthy" || fail zfs.status-x "$(zpool status -x 2>&1 | head -3 | paste -sd' ')"

  if zpool list tank >/dev/null 2>&1; then
    local ts; ts=$(zpool status tank)
    local mem bad
    mem=$(awk '/^config:/{c=1} c&&$1=="cache"&&NF==1{exit} c&&NF==5&&$1!="NAME"&&$1!~/^(tank|mirror|raidz|logs|spares)/{n++; if($2!="ONLINE")b++} END{print n+0, b+0}' <<<"$ts")
    read -r nmem bad <<<"$mem"
    if grep -q 'mirror-' <<<"$ts"; then
      (( bad == 0 && nmem >= 2 )) && pass zfs.mirror "tank mirror with $nmem ONLINE members" || fail zfs.mirror "mirror members=$nmem not-online=$bad"
    else warn zfs.mirror "tank is a single disk (docs/install.md: attach the second disk with zpool attach later)"; fi
    local cache; cache=$(awk '/^\tcache|^[ \t]+cache[ \t]*$/{c=1;next} c&&NF==5&&$1!="NAME"{print $1":"$2}' <<<"$ts")
    [[ -n $cache && $cache != *:ONLINE* ]] && fail zfs.l2arc "cache device not ONLINE: $cache"
    [[ -n $cache && $cache == *:ONLINE* ]] && pass zfs.l2arc "L2ARC cache present ($(zpool iostat -v tank 2>/dev/null | awk '/^cache/{getline; print $2" allocated of "$1}' | head -1))" \
      || { [[ -z $cache ]] && fail zfs.l2arc "no cache vdev on tank (zfs-l2arc-tank.service: $(systemctl is-active zfs-l2arc-tank 2>/dev/null))"; }
    [[ $(zfs get -H -o value keystatus tank 2>/dev/null) == available ]] && pass zfs.tank-key "tank key loaded" || fail zfs.tank-key "tank keystatus not available (zfs-load-key-tank / /etc/zfs/keys/tank.key)"
    local sc; sc=$(grep -E '^\s+scan:' <<<"$ts" | head -1 | sed 's/^ *scan: *//')
    if grep -qE 'with [1-9][0-9]* errors' <<<"$sc"; then fail zfs.scrub "last scrub reported errors: $sc"
    elif grep -q 'scrub in progress' <<<"$sc"; then pass zfs.scrub "scrub in progress"
    else pass zfs.scrub "${sc:-no scan info} (monthly autoScrub timer: $(systemctl is-enabled zfs-scrub.timer 2>/dev/null || echo 'not found'))"; fi
  fi

  # ARC cap
  local amax asz
  amax=$(<"/sys/module/zfs/parameters/zfs_arc_max"); read -r asz < <(awk '$1=="size"{print $3}' /proc/spl/kstat/zfs/arcstats)
  [[ $amax == "$ARC_MAX" ]] && pass zfs.arc-cap "zfs_arc_max = 8 GiB" || fail zfs.arc-cap "zfs_arc_max=$amax (expected $ARC_MAX)"
  (( asz > ARC_MAX * 105 / 100 )) && warn zfs.arc-size "ARC is $((asz>>20)) MiB, above the cap" || pass zfs.arc-size "ARC currently $((asz>>20)) MiB"

  # datasets
  local missing="" d
  for d in tank/replicas tank/replicas/rpool/apps tank/replicas/rpool/postgres tank/media tank/apps; do
    zfs list -H "$d" >/dev/null 2>&1 || missing+=" $d"
  done
  [[ -d /tank/backups/postgres ]] || missing+=" /tank/backups/postgres(dir)"
  [[ -z $missing ]] && pass zfs.datasets "tank/replicas(+rpool/apps,postgres), media, backups/postgres, apps present" || fail zfs.datasets "missing:$missing (docs/install.md section 5)"
  missing=""
  # immich-cache (regenerable thumbnails/transcodes) is deliberately not replicated (syncoid exclude).
  for d in $(zfs list -H -o name -r rpool/apps 2>/dev/null | sed -n 's#^rpool/apps/##p' | grep -vx 'immich-cache') ; do
    zfs list -H "tank/replicas/rpool/apps/$d" >/dev/null 2>&1 || missing+=" $d"
  done
  [[ -z $missing ]] && pass zfs.replica-children "every rpool/apps/* child has a replica (immich-cache excluded by design)" || fail zfs.replica-children "no replica for:$missing"
  local um; um=$(zfs list -H -o name,mounted,canmount,mountpoint -t filesystem 2>/dev/null | awk '$3=="on"&&$2=="no"&&$4 ~ /^\//{print $1}' | paste -sd' ')
  [[ -z $um ]] && pass zfs.mounted "all mountable datasets mounted" || fail zfs.mounted "not mounted: $um"
  for d in rpool/postgres rpool/apps/vaultwarden; do
    a=$(snap_age "$d"); [[ -z $a ]] && fail "zfs.snap.$d" "no snapshots (sanoid)" || { (( a > 7200 )) && warn "zfs.snap.$d" "newest snapshot $(human_age $a) old" || pass "zfs.snap.$d" "newest snapshot $(human_age $a) old"; }
  done
  for d in tank/replicas/rpool/postgres tank/replicas/rpool/apps/vaultwarden; do
    a=$(snap_age "$d"); [[ -z $a ]] && fail "zfs.replica.$d" "no replicated snapshots (syncoid)" || { (( a > 10800 )) && warn "zfs.replica.$d" "newest replicated snapshot $(human_age $a) old" || pass "zfs.replica.$d" "newest replicated snapshot $(human_age $a) old"; }
  done
  a=$(snap_age tank/media); [[ -z $a ]] && warn zfs.snap.tank/media "no snapshots yet (daily template)" || { (( a > 100800 )) && warn zfs.snap.tank/media "newest snapshot $(human_age $a) old" || pass zfs.snap.tank/media "newest snapshot $(human_age $a) old"; }

  # sanoid / syncoid
  timer_check zfs.sanoid sanoid 7200
  local t any=0
  for t in $(systemctl list-unit-files 'syncoid-*.timer' --no-legend 2>/dev/null | awk '{print $1}'); do
    any=1; timer_check "zfs.${t%.timer}" "${t%.timer}" 7200
  done
  (( any )) || fail zfs.syncoid "no syncoid-*.timer units found"

  # disk usage (plan section 5: alert 80, prune 85, freeze 90)
  local line name cap
  while read -r name cap; do
    cap=${cap%\%}
    if (( cap >= 85 )); then fail "disk.$name" "${cap}% used (>= 85%)"; elif (( cap >= 80 )); then warn "disk.$name" "${cap}% used (>= 80%)"; else pass "disk.$name" "${cap}% used"; fi
  done < <(zpool list -H -o name,cap 2>/dev/null)
  cap=$(df -P /boot | awk 'NR==2{print $5}' | tr -d %); (( cap < 80 )) && pass disk.esp "/boot ${cap}% used" || warn disk.esp "/boot ${cap}% used"

  # Postgres
  find_psql
  if [[ $(systemctl is-active postgresql 2>/dev/null) == active ]] && [[ -n $PSQL ]]; then
    local ver dbs; ver=$(pq postgres 'show server_version'); dbs=$(pq postgres "select string_agg(datname, ',' order by datname) from pg_database where datname in ('immich','vaultwarden','authentik')")
    [[ $ver == 18* ]] && pass sys.postgres "up, version $ver, databases: $dbs" || warn sys.postgres "version ${ver:-?} (expected 18), databases: $dbs"
    [[ $dbs == authentik,immich,vaultwarden ]] || fail sys.postgres-dbs "expected authentik,immich,vaultwarden, got: $dbs"
    [[ $(sd postgresql-passwords Result) == success ]] && pass sys.pg-passwords "postgresql-passwords.service ok" || fail sys.pg-passwords "postgresql-passwords.service: $(systemctl is-active postgresql-passwords)"
  else fail sys.postgres "postgresql not active or psql not found"; fi

  # LUKS / TPM2
  if [[ -e $LUKS_DEV ]]; then
    if systemd-cryptenroll "$LUKS_DEV" 2>/dev/null | grep -qw tpm2; then pass sys.luks "TPM2 token enrolled on the LUKS volume (+ $(systemd-cryptenroll "$LUKS_DEV" 2>/dev/null | grep -cw password) passphrase slot)"
    else fail sys.luks "no tpm2 keyslot: every reboot needs the SSH passphrase unlock on port 2222 (docs/install.md section 3)"; fi
  else fail sys.luks "$LUKS_DEV not found"; fi
  [[ -e /dev/tpmrm0 ]] && pass sys.tpm "/dev/tpmrm0 present" || fail sys.tpm "no /dev/tpmrm0"

  # time, ssh, tailscale, smart
  [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]] && pass sys.time "NTP synchronized ($(timedatectl show -p Timezone --value))" || fail sys.time "clock not NTP-synchronized (snapshots/prune and ACME depend on it)"
  local s; s=$(sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null | tr 'A-Z' 'a-z' | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin) ' | paste -sd' ')
  [[ $s == *"passwordauthentication no"* && $s == *"kbdinteractiveauthentication no"* && $s == *"permitrootlogin no"* ]] && pass sys.ssh "key-only: $s" || fail sys.ssh "sshd not key-only: ${s:-sshd -T failed}"
  if have tailscale; then
    s=$(tailscale status --json 2>/dev/null | jq -r .BackendState 2>/dev/null)
    [[ $s == Running ]] && pass sys.tailscale "Tailscale Running" || warn sys.tailscale "Tailscale state: ${s:-unknown} (owner runs 'tailscale up' once)"
  else warn sys.tailscale "tailscale CLI not found"; fi
  [[ $(systemctl is-active smartd 2>/dev/null) == active ]] && pass sys.smartd "smartd active" || fail sys.smartd "smartd not active"
  local sm=""; local dev
  while read -r dev _; do
    [[ -n $dev ]] || continue
    if (( SCHEDULED )); then   # -n standby: never wake a disk homelab-spindown-idle stopped
      o=$(smartctl -n standby -H "$dev" 2>/dev/null | grep -E 'overall-health|SMART Health Status|STANDBY')
      [[ $o == *STANDBY* ]] && continue
    else o=$(smartctl -H "$dev" 2>/dev/null | grep -E 'overall-health|SMART Health Status'); fi
    [[ $o == *PASSED* || $o == *OK* ]] || sm+=" $dev(${o:-no data})"
  done < <(smartctl --scan 2>/dev/null)
  [[ -z $sm ]] && pass sys.smart "SMART overall health OK on all scanned devices" || warn sys.smart "problem or no data:$sm"
}

# ============================================================================ NETWORK
http_hosts() {
  local live="" h
  if [[ $(curl -s -o "$TMP/caddy.json" -w '%{http_code}' --max-time 5 http://127.0.0.1:2019/config/) == 200 ]]; then
    live=$(jq -r '[.apps.http.servers[]?.routes[]?.match[]?.host[]?] | unique | .[]' "$TMP/caddy.json" 2>/dev/null)
  fi
  { for h in $STATIC_HOSTS; do echo "$h.$DOMAIN"; done; echo "$live"; } | grep -E "\.${DOMAIN//./\\.}\$" | sort -u
}

sec_network() {
  hdr "Network and security (modules/base/networking.nix, modules/apps/security.nix, lib.nix)"
  # firewall
  local rs; rs=$(nft list ruleset 2>/dev/null)
  if [[ -n $rs ]] && grep -q 'table inet nixos-fw' <<<"$rs"; then
    pass net.nft "nftables loaded: $(grep -c '^table' <<<"$rs") tables incl. nixos-fw"
    grep -q 'policy drop' <<<"$rs" && pass net.nft-policy "input policy drop present" || fail net.nft-policy "no 'policy drop' found in ruleset"
  else fail net.nft "nftables ruleset empty or no nixos-fw table"; fi
  local fw glob tcp="" udp="" l
  fw=$(nft list table inet nixos-fw 2>/dev/null)
  glob=$(grep -E '(tcp|udp) dport' <<<"$fw" | grep -E 'accept' | grep -vE 'iifname|iif ')
  while read -r l; do
    [[ -z $l ]] && continue
    p=$(sed -E 's/.*(tcp|udp) dport (\{[^}]*\}|[0-9-]+).*/\1 \2/' <<<"$l" | tr -d '{},')
    case $p in tcp*) tcp+=" ${p#tcp }";; udp*) udp+=" ${p#udp }";; esac
  done <<<"$glob"
  if [[ -z $tcp ]]; then warn net.fw-ports "TODO: could not parse global tcp accept rules from 'nft list table inet nixos-fw'"
  else
    local extra=""; for p in $tcp; do [[ " $LAN_TCP_EXPECTED " == *" $p "* ]] || extra+=" $p"; done
    [[ -z $extra ]] && pass net.fw-ports "LAN-open tcp ports =$tcp (expected $LAN_TCP_EXPECTED); udp:${udp:- none}" || fail net.fw-ports "unexpected tcp ports open on all interfaces:$extra"
  fi
  # listeners
  local ss; ss=$(ss -H -tlnp 2>/dev/null | awk '{n=split($4,a,":"); port=a[n]; addr=substr($4,1,length($4)-length(port)-1); proc=$6; sub(/.*users:\(\("/,"",proc); sub(/".*/,"",proc); print addr, port, proc}')
  local wild="" lan_ok="" bad_loop="" unexpected=""
  while read -r addr port proc; do
    [[ -z $port ]] && continue
    case $addr in 127.*|"[::1]"|::1|10.89.*|192.168.15.*|100.*|"[fd7a"*) ;; *) wild+="$port " ;; esac
  done <<<"$ss"
  for p in $LAN_TCP_EXPECTED; do grep -qw "$p" <<<"$wild" || lan_ok+=" $p"; done
  [[ -z $lan_ok ]] && pass net.listen-expected "ssh/caddy listening on 22, 80, 443" || fail net.listen-expected "not listening:$lan_ok"
  for p in $(tr ' ' '\n' <<<"$wild" | sort -un); do
    [[ " $LAN_TCP_EXPECTED $FW_ONLY_TCP $GAMING_TCP " == *" $p "* ]] || unexpected+=" $p($(awk -v p="$p" '$2==p{print $3; exit}' <<<"$ss"))"
  done
  # SMB (139/445): an smbd that is not declared in the NixOS config (hand-started or hand-written smb.conf).
  # Reported on its own so the cause is visible; not a FAIL (the owner uses a file share, a declarative Samba
  # module is pending). A declared services.samba would be skipped here.
  local smb=""; for p in 139 445; do grep -qw "$p" <<<"$wild" && smb+=" $p"; done
  if [[ -n $smb ]]; then
    if [[ $(systemctl show -p LoadState --value smbd.service 2>/dev/null) == loaded ]]; then :
    else warn net.smb-undeclared "SMB listener not declared in the NixOS config (unmanaged smbd on${smb}; also in net.listen-extra)"; fi
  fi
  [[ -z $unexpected ]] && pass net.listen-extra "non-loopback listeners are only the expected ones (+ firewall-closed: $FW_ONLY_TCP)" || warn net.listen-extra "unexpected non-loopback listeners:$unexpected"
  for p in $LOOPBACK_PORTS; do
    if awk -v p="$p" '$2==p && $1 !~ /^(127\.|\[::1\]|::1)/ {f=1} END{exit !f}' <<<"$ss"; then bad_loop+=" $p"; fi
  done
  [[ -z $bad_loop ]] && pass net.loopback-only "app ports bound to loopback only" || fail net.loopback-only "bound to a non-loopback address:$bad_loop"

  # CrowdSec
  local cs=cscli
  if ! have cscli; then
    cfg=$(systemctl cat crowdsec 2>/dev/null | grep -oE -- '-c [^ ]+' | head -1 | cut -d' ' -f2)
    [[ -n $cfg ]] && cs="$(systemctl cat crowdsec | grep -oE '/nix/store/[^ ]*/bin/cscli' | head -1)"
  fi
  local csc=(); csc=("$cs")
  [[ -n ${cfg:-} ]] && csc=("$cs" -c "$cfg")
  for u in crowdsec crowdsec-firewall-bouncer-key crowdsec-firewall-bouncer; do
    [[ $(systemctl is-active $u 2>/dev/null) == active ]] && pass "crowdsec.$u" "active" || fail "crowdsec.$u" "$(systemctl is-active $u 2>/dev/null)"
  done
  if have "${csc[0]}" || [[ -x ${csc[0]} ]]; then
    local bj; bj=$("${csc[@]}" bouncers list -o json 2>/dev/null)
    if jq -e 'any(.[]?; .name=="crowdsec-firewall-bouncer")' >/dev/null 2>&1 <<<"$bj"; then
      lp=$(jq -r '[.[] | select(.name=="crowdsec-firewall-bouncer")][0].last_pull // ""' <<<"$bj")
      if [[ -n $lp ]] && a=$(( now - $(epoch "$lp" || echo 0) )) && (( a < 600 )); then pass crowdsec.bouncer "firewall bouncer registered, last pull $(human_age $a) ago"
      else warn crowdsec.bouncer "registered but last pull '${lp:-never}'"; fi
    else fail crowdsec.bouncer "crowdsec-firewall-bouncer not registered in the local API"; fi
    local dj; dj=$("${csc[@]}" decisions list -o json 2>/dev/null)
    if [[ $? -eq 0 ]]; then
      n=$(jq 'if .==null then 0 else length end' <<<"$dj" 2>/dev/null)
      pass crowdsec.decisions "decisions table reachable, $n active decisions"
      jq -e 'any(.[]?; .decisions[]?.value | test("^(127\\.|::1$|192\\.168\\.|10\\.)"))' >/dev/null 2>&1 <<<"$dj" \
        && fail crowdsec.self-ban "a local/LAN address is banned (the test traffic from 127.0.0.1?): cscli decisions delete --ip ..." || pass crowdsec.self-ban "no loopback/LAN address banned"
    else fail crowdsec.decisions "cscli decisions list failed"; fi
    mj=$("${csc[@]}" machines list -o json 2>/dev/null); [[ $(jq 'length' <<<"$mj" 2>/dev/null || echo 0) -ge 1 ]] && pass crowdsec.machine "local agent machine registered" || warn crowdsec.machine "no machine in LAPI"
    miss=""; cl=$("${csc[@]}" collections list -o json 2>/dev/null | jq -r '.collections[]?.name' 2>/dev/null)
    for c in crowdsecurity/linux crowdsecurity/sshd crowdsecurity/caddy crowdsecurity/http-cve crowdsecurity/base-http-scenarios crowdsecurity/whitelist-good-actors; do grep -qx "$c" <<<"$cl" || miss+=" $c"; done
    [[ -z $miss ]] && pass crowdsec.hub "all 6 collections installed" || warn crowdsec.hub "collections missing or hub offline:$miss"
  else warn crowdsec.cscli "TODO: cscli not found in PATH; run it from the crowdsec service environment"; fi
  nft list tables 2>/dev/null | grep -qi crowdsec && pass crowdsec.nft "crowdsec nftables table loaded" || fail crowdsec.nft "no crowdsec nftables table (bouncer not enforcing)"
  n=$(find /var/log/caddy -name 'access-*.log' -size +0 2>/dev/null | wc -l)
  (( n > 0 )) && pass crowdsec.logs "$n Caddy access logs feed CrowdSec" || warn crowdsec.logs "no non-empty /var/log/caddy/access-*.log yet (no traffic, or logDir differs)"

  # Caddy
  [[ $(systemctl is-active caddy 2>/dev/null) == active ]] && pass caddy.unit "caddy active" || fail caddy.unit "caddy $(systemctl is-active caddy)"
  if [[ -s $TMP/caddy.json ]] || [[ $(curl -s -o "$TMP/caddy.json" -w '%{http_code}' --max-time 5 http://127.0.0.1:2019/config/) == 200 ]]; then
    rl=$(jq '[.. | objects | select(.handler?=="rate_limit")] | length' "$TMP/caddy.json" 2>/dev/null)
    exp=$(grep -c . <<<"$(for h in $STATIC_HOSTS; do echo $h; done)")
    if [[ ${rl:-0} -ge $exp ]]; then pass caddy.ratelimit "rate_limit handler configured on $rl routes (expected >= $exp vhosts)"
    elif [[ ${rl:-0} -gt 0 ]]; then warn caddy.ratelimit "rate_limit on only $rl routes (expected >= $exp)"
    else fail caddy.ratelimit "no rate_limit handler in the live config (plugin/directive order, see docs/testing.md)"; fi
  else warn caddy.ratelimit "TODO: Caddy admin API (127.0.0.1:2019) not reachable; cannot read the live config"; fi

  # public hostnames
  local h code vr
  for h in $(http_hosts); do
    out=$(curl -sS -o /dev/null --max-time 15 --resolve "$h:443:127.0.0.1" -w '%{http_code} %{ssl_verify_result}' "https://$h/" 2>"$TMP/curl.err"); code=${out%% *}; vr=${out##* }
    if [[ $code == 000 ]]; then fail "https.$h" "no TLS answer ($(head -c 100 "$TMP/curl.err" | tr '\n' ' '))"
    elif [[ $vr != 0 ]]; then fail "https.$h" "certificate invalid (verify result $vr), HTTP $code"
    elif (( code >= 500 )); then fail "https.$h" "valid cert but HTTP $code (backend down?)"
    else
      extra=""
      if have openssl; then
        cert=$(echo | openssl s_client -connect 127.0.0.1:443 -servername "$h" 2>/dev/null | openssl x509 -noout -issuer -enddate -checkend $((14*86400)) 2>/dev/null)
        grep -q 'will expire' <<<"$cert" && extra=" CERT EXPIRES WITHIN 14 DAYS"
        grep -qiE 'staging|fake|caddy local' <<<"$cert" && extra+=" (non-production issuer)"
      fi
      [[ -z $extra ]] && pass "https.$h" "valid cert, HTTP $code" || warn "https.$h" "valid cert, HTTP $code,$extra"
    fi
  done
  code=$(curl -s -o /dev/null -D "$TMP/h" -w '%{http_code}' --max-time 10 -H "Host: immich.$DOMAIN" http://127.0.0.1/ )
  [[ $code == 308 || $code == 301 || $code == 302 ]] && [[ $(loc) == https://* ]] && pass https.redirect "HTTP :80 redirects to HTTPS ($code)" || warn https.redirect "port 80 answered $code (expected redirect to https)"

  # forward auth
  for h in $AUTH_HOSTS; do
    host=$h.$DOMAIN
    ap=/; [[ $h == claude-proxy ]] && ap=/admin   # claude-proxy: / is only a redirect to /admin, the protected UI
    code=$(curl -sS -o /dev/null -D "$TMP/h" -w '%{http_code}' --max-time 15 --resolve "$host:443:127.0.0.1" "https://$host$ap" 2>/dev/null); l=$(loc)
    if [[ $code =~ ^30[1237]$ && ( $l == *authentik* || $l == *outpost.goauthentik.io* ) ]]; then pass "auth.$h" "unauthenticated $ap -> $code to Authentik"
    elif [[ $code == 401 ]]; then pass "auth.$h" "unauthenticated $ap -> 401 (forward auth blocks)"
    elif [[ $code =~ ^5 ]]; then fail "auth.$h" "unauthenticated GET $ap returned $code: forward auth fails closed, Authentik unreachable (podman-authentik-server: $(systemctl is-active podman-authentik-server 2>/dev/null))"
    else fail "auth.$h" "unauthenticated GET $ap returned $code (location: ${l:-none}); forward auth is NOT protecting this host"; fi
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$host:443:127.0.0.1" -H 'X-Authentik-Username: admin' -H 'Remote-User: admin' "https://$host$ap" 2>/dev/null)
    if [[ $code =~ ^(30[1237]|401)$ ]]; then pass "auth.$h.spoof" "forged identity headers do not bypass forward auth ($code)"
    elif [[ $code =~ ^5 ]]; then fail "auth.$h.spoof" "forged X-Authentik-Username got HTTP $code: Authentik unreachable, forward auth fails closed (not a header trust problem; podman-authentik-server: $(systemctl is-active podman-authentik-server 2>/dev/null))"
    else fail "auth.$h.spoof" "forged X-Authentik-Username got HTTP $code (header trust problem)"; fi
    code=$(curl -sS -o /dev/null --max-time 15 -w '%{http_code}' --resolve "$host:443:127.0.0.1" "https://$host/outpost.goauthentik.io/ping" 2>/dev/null)
    [[ $code == 204 || $code == 200 ]] && pass "auth.$h.outpost" "/outpost.goauthentik.io reachable unauthenticated ($code)" || warn "auth.$h.outpost" "outpost endpoint returned $code"
  done
  # Subsonic bypass (navidrome: /rest, /share; octo: /rest)
  for h in navidrome octo; do
    host=$h.$DOMAIN
    code=$(curl -sS -o "$B" -D "$TMP/h" -w '%{http_code}' --max-time 15 --resolve "$host:443:127.0.0.1" "https://$host/rest/ping.view?v=1.16.1&c=smoke&f=json" 2>/dev/null)
    if [[ $code == 200 ]] && jq -e '."subsonic-response"' "$B" >/dev/null 2>&1; then pass "subsonic.$h.bypass" "/rest bypasses forward auth (Subsonic JSON, status $(jq -r '."subsonic-response".status' "$B"))"
    else fail "subsonic.$h.bypass" "/rest/ping got HTTP $code (location ${l:-$(loc)}); Subsonic clients would be redirected to login"; fi
    code=$(curl -sS -o "$B" -w '%{http_code}' --max-time 15 --resolve "$host:443:127.0.0.1" -H 'X-Authentik-Username: admin' "https://$host/rest/getUser.view?username=admin&v=1.16.1&c=smoke&f=json" 2>/dev/null)
    if [[ $(jq -r '."subsonic-response".status // "x"' "$B" 2>/dev/null) == failed ]]; then pass "subsonic.$h.spoof" "identity header stripped on the bypass path (request rejected)"
    else fail "subsonic.$h.spoof" "forged X-Authentik-Username on /rest was accepted or unexpected reply (HTTP $code)"; fi
  done
  code=$(curl -sS -o /dev/null -D "$TMP/h" -w '%{http_code}' --max-time 15 --resolve "navidrome.$DOMAIN:443:127.0.0.1" "https://navidrome.$DOMAIN/share/doesnotexist" 2>/dev/null)
  [[ $code =~ ^30[1237]$ && $(loc) == *authentik* ]] && fail subsonic.share "/share redirected to Authentik: public shares are blocked" || pass subsonic.share "/share bypasses forward auth (HTTP $code)"
}

# ============================================================================ APPS
sec_apps() {
  hdr "Apps (modules/apps)"
  local u c st
  for u in $NATIVE_UNITS; do
    s=$(systemctl is-active "$u" 2>/dev/null); [[ $s == active ]] && pass "unit.$u" active || fail "unit.$u" "${s:-not found}"
  done
  if systemctl cat stremio-addon.service >/dev/null 2>&1; then
    c=$(hc "$B" http://127.0.0.1:7010/manifest.json)
    [[ $c == 200 ]] && pass stremio.health "add-on answers on 127.0.0.1:7010" || fail stremio.health "HTTP $c from 127.0.0.1:7010/manifest.json (journalctl -u stremio-addon)"
  else skip stremio.health "off by design: homelab.stremioAddon is not enabled"; fi
  for c in $CONTAINERS; do
    s=$(systemctl is-active "podman-$c" 2>/dev/null); read -r st rc <<<"$(cstate "$c")"
    if [[ $s == active && $st == running ]]; then (( ${rc:-0} > 5 )) && warn "ctr.$c" "running but restarted $rc times" || pass "ctr.$c" "running (restarts: ${rc:-0})"
    else fail "ctr.$c" "unit $s, container ${st:-missing}"; fi
  done

  # ---- Immich (immich.nix)
  local IM=http://127.0.0.1:2283 code key id
  code=$(hc "$B" "$IM/api/server/ping"); [[ $code == 200 && $(jq -r .res "$B" 2>/dev/null) == pong ]] && pass immich.ping "API ping ok" || fail immich.ping "HTTP $code"
  code=$(hc "$B" "$IM/api/server/version"); [[ $code == 200 ]] && pass immich.version "server version $(jq -r '[.major,.minor,.patch]|join(".")' "$B")" || fail immich.version "HTTP $code"
  find_psql
  local mloc=/tank/apps/immich/library n="" cnt bad
  if getsec key immich-api IMMICH_API_KEY; then
    code=$(hc "$B" "$IM/api/server/statistics" "header = \"x-api-key: $(cq "$key")\"")
    if [[ $code == 200 ]]; then n=$(jq -r '(.photos + .videos)' "$B"); (( n > 0 )) && pass immich.assets "$n assets (photos+videos) via API" || fail immich.assets "API reports 0 assets"
    else fail immich.assets "statistics HTTP $code (API key rejected? admin key needed)"; fi
    code=$(hc "$B" "$IM/api/search/metadata" "header = \"x-api-key: $(cq "$key")\"
header = \"content-type: application/json\"
data = \"{\\\"size\\\":1,\\\"type\\\":\\\"IMAGE\\\"}\"")
    id=$(jq -r '.assets.items[0].id // empty' "$B" 2>/dev/null)
    if [[ -n $id ]]; then
      code=$(hc "$B" "$IM/api/assets/$id/original" "header = \"x-api-key: $(cq "$key")\"" -r 0-4095); sz=$(stat -c %s "$B" 2>/dev/null)
      [[ $code == 200 || $code == 206 ]] && (( ${sz:-0} > 0 )) && pass immich.original "sample original readable through the API ($sz bytes fetched)" || fail immich.original "original fetch HTTP $code, ${sz:-0} bytes (originalPath vs mediaLocation mismatch?)"
      code=$(hc "$B" "$IM/api/assets/$id/thumbnail?size=thumbnail" "header = \"x-api-key: $(cq "$key")\""); sz=$(stat -c %s "$B" 2>/dev/null)
      [[ $code == 200 ]] && (( ${sz:-0} > 0 )) && pass immich.thumb-api "thumbnail served ($sz bytes)" || warn immich.thumb-api "thumbnail HTTP $code (may be generating)"
    else warn immich.original "no IMAGE asset returned by search (HTTP $code)"; fi
  else
    warn immich.api "TODO: no immich-api/IMMICH_API_KEY in /run/secrets (secrets/README.md: exported, no consumer declared). Falling back to the database"
  fi
  if [[ -n $PSQL ]]; then
    cnt=$(pq immich 'select count(*) from asset where "deletedAt" is null')
    [[ $cnt =~ ^[0-9]+$ ]] && (( cnt > 0 )) && pass immich.db-assets "$cnt live assets in the database" || fail immich.db-assets "asset count: ${cnt:-query failed}"
    bad=$(pq immich "select count(*) from asset where \"deletedAt\" is null and \"originalPath\" not like '$mloc/%'")
    [[ $bad == 0 ]] && pass immich.paths "all originalPath values are under $mloc" || fail immich.paths "$bad assets have originalPath outside $mloc (old container mount path? needs a symlink or path rewrite)"
    f=$(pq immich "select \"originalPath\" from asset where \"deletedAt\" is null and type='IMAGE' order by random() limit 1")
    [[ -n $f && -r $f && -s $f ]] && pass immich.original-fs "random sample original exists and is non-empty on disk" || fail immich.original-fs "sample original missing/unreadable on disk (path hidden)"
    ex=$(pq immich "select extname from pg_extension where extname in ('vchord','vector') order by 1" | paste -sd,)
    [[ $ex == *vchord* ]] && pass immich.extensions "extensions: $ex" || warn immich.extensions "vectorchord not installed in the immich database (extensions: ${ex:-none})"
  fi
  local pid; pid=$(sd immich-server MainPID)
  if [[ -n $pid && $pid != 0 ]]; then
    [[ -e /proc/$pid/root$mloc/thumbs/.immich && -e /proc/$pid/root$mloc/encoded-video/.immich ]] && pass immich.markers ".immich markers present in thumbs/ and encoded-video/ (bind mounts)" || fail immich.markers ".immich marker missing under thumbs/ or encoded-video/ in immich-server's namespace (docs/storage.md)"
    nth=$(find /srv/apps/immich-cache/thumbs -type f ! -name .immich 2>/dev/null | head -50 | wc -l)
    (( nth > 0 )) && pass immich.thumbs "thumbs path has files on the NVMe cache dataset" || warn immich.thumbs "no thumbnail files in /srv/apps/immich-cache/thumbs (regenerate from admin jobs?)"
    # Transcodes live on NVMe (/srv/apps/immich-cache/encoded-video); the tank path is only the mount point.
    if [[ -n $PSQL ]]; then
      local nenc nmiss=0 p
      nenc=$(pq immich "select count(*) from asset_file where type='encoded_video'")
      while IFS= read -r p; do [[ -z $p || -s /srv/apps/immich-cache/encoded-video/${p#"$mloc/encoded-video/"} ]] || nmiss=$((nmiss+1)); done \
        < <(pq immich "select path from asset_file where type='encoded_video'")
      (( nmiss == 0 )) && pass immich.encoded-video "${nenc:-0} transcodes referenced, all present on the NVMe cache" \
        || fail immich.encoded-video "$nmiss of $nenc referenced transcodes missing in /srv/apps/immich-cache/encoded-video (re-run Transcode Videos > Missing)"
    fi
  fi
  [[ -n $(find "$mloc/library" "$mloc/upload" -type f -print -quit 2>/dev/null) ]] && pass immich.originals-dir "originals present under library/ or upload/" || fail immich.originals-dir "no files under $mloc/{library,upload}"

  # ---- Vaultwarden (vaultwarden.nix)
  local VW=http://127.0.0.1:8222
  code=$(hc "$B" "$VW/alive"); [[ $code == 200 ]] && pass vw.alive "/alive 200" || fail vw.alive "HTTP $code"
  code=$(hc "$B" "$VW/api/config"); [[ $code == 200 ]] && pass vw.version "version $(jq -r .version "$B")" || warn vw.version "HTTP $code"
  if grep -qE '^ADMIN_TOKEN=.+' /run/secrets/rendered/vaultwarden.env 2>/dev/null && ! grep -q '^DISABLE_ADMIN_TOKEN' /run/secrets/rendered/vaultwarden.env 2>/dev/null; then
    code=$(hc "$B" "$VW/admin/users" "" -H 'Accept: text/html'); [[ $code =~ ^(401|403|30[1237])$ || $code == 200 && $(grep -ci 'token' "$B") -gt 0 ]] && pass vw.admin "admin panel is token-protected (ADMIN_TOKEN set; unauthenticated /admin/users -> $code)" || fail vw.admin "unauthenticated /admin/users returned $code"
  else warn vw.admin "no ADMIN_TOKEN in vaultwarden.env: admin panel disabled or open (check DISABLE_ADMIN_TOKEN)"; fi
  [[ -d /srv/apps/vaultwarden/attachments ]] && pass vw.attachments "attachments dir present ($(find /srv/apps/vaultwarden/attachments -type f | wc -l) files)" || warn vw.attachments "no attachments dir (fine only if the old vault had none)"
  [[ -s /srv/apps/vaultwarden/rsa_key.pem ]] && pass vw.rsa "rsa_key.pem present" || warn vw.rsa "rsa_key.pem missing: sessions/tokens regenerate (data-map says keep it)"
  if [[ -n $PSQL ]]; then
    n=$(pq vaultwarden 'select count(*) from users'); c=$(pq postgres "select count(*) from pg_stat_activity where datname='vaultwarden'")
    [[ $n =~ ^[0-9]+$ ]] && (( n > 0 )) && pass vw.db "database has $n users, $c live connections" || fail vw.db "users: ${n:-query failed}"
    (( ${c:-0} > 0 )) || warn vw.db-conn "no open connection from Vaultwarden to Postgres"
  fi
  code=$(HC_TIMEOUT=15 hc "$B" "https://authentik.$DOMAIN/application/o/vaultwarden/.well-known/openid-configuration" "" --resolve "authentik.$DOMAIN:443:127.0.0.1"); [[ $code == 200 ]] && pass vw.sso "OIDC discovery for Vaultwarden SSO answers" || warn vw.sso "Authentik OIDC discovery HTTP $code (SSO login would fail; password login unaffected)"

  # ---- Authentik (authentik.nix)
  local AK=http://127.0.0.1:9000
  code=$(hc "$B" "$AK/-/health/live/"); [[ $code == 204 || $code == 200 ]] && pass authentik.live "live ($code)" || fail authentik.live "HTTP $code"
  code=$(hc "$B" "$AK/-/health/ready/"); [[ $code == 204 || $code == 200 ]] && pass authentik.ready "ready ($code)" || fail authentik.ready "HTTP $code (database/migrations?)"
  code=$(hc "$B" "$AK/outpost.goauthentik.io/ping"); [[ $code == 204 || $code == 200 ]] && pass authentik.outpost "embedded outpost answers ($code)" || fail authentik.outpost "outpost ping HTTP $code (forward auth will fail for lidarr/navidrome/qui/octo)"
  code=$(hc "$B" "$AK/outpost.goauthentik.io/auth/caddy" "" -H 'X-Forwarded-Uri: /' -H 'X-Forwarded-Host: navidrome.'$DOMAIN -H 'X-Forwarded-Proto: https'); [[ $code =~ ^(30[1237]|401)$ ]] && pass authentik.forward "outpost forward-auth endpoint denies unauthenticated requests ($code)" || warn authentik.forward "forward-auth probe returned $code"

  # ---- Notesnook (notesnook.nix)
  local nc
  for pair in "sync:5264:/health" "identity:8264:/health" "sse:7264:/health" "monograph:3000:/api/health"; do
    IFS=: read -r nm port path <<<"$pair"
    code=$(hc "$B" "http://127.0.0.1:$port$path")
    if [[ $code =~ ^2 ]]; then pass "notesnook.$nm" "$path -> $code"
    elif [[ $code == 404 ]]; then warn "notesnook.$nm" "port $port answers but $path is 404: TODO verify the health path for this image"
    else fail "notesnook.$nm" "$path -> HTTP $code on 127.0.0.1:$port"; fi
  done
  out=$(podman exec notesnook-db mongosh --quiet --eval 'const h=db.hello(); print(h.isWritablePrimary+" "+(h.setName||"noreplset"))' 2>/dev/null)
  if [[ $out == "true rs0" ]]; then
    st=$(podman exec notesnook-db mongosh --quiet --eval 'print(rs.status().members.map(m=>m.stateStr).join(","))' 2>/dev/null)
    [[ $st == PRIMARY ]] && pass notesnook.mongo "replica set rs0, single member PRIMARY" || warn notesnook.mongo "rs0 members: $st"
  elif [[ -n $out ]]; then fail notesnook.mongo "mongo is not a PRIMARY of rs0 ($out): rs.initiate() never ran (notesnook.nix TODO)"
  else fail notesnook.mongo "mongosh in notesnook-db failed (container down or no mongosh)"; fi
  gip=$(podman inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$v.IPAddress}} {{end}}' notesnook-garage 2>/dev/null | awk '{print $1}')
  if [[ -n $gip ]]; then
    code=$(hc "$B" "http://$gip:3903/health"); [[ $code == 200 ]] && pass notesnook.garage "garage admin /health 200 ($(head -c 60 "$B" | tr '\n' ' '))" || warn notesnook.garage "garage admin /health HTTP $code (layout not assigned yet? run 'garage status')"
  else fail notesnook.garage "cannot find the garage container IP"; fi
  code=$(hc "$B" "http://127.0.0.1:3900/"); [[ $code =~ ^(200|403|404|400)$ ]] && pass notesnook.s3 "Garage S3 API answers on 127.0.0.1:3900 ($code)" || fail notesnook.s3 "S3 API HTTP $code"
  out=$(podman exec notesnook-garage /garage status 2>&1 | grep -cE 'ID|^[0-9a-f]{16}'); (( out > 0 )) && pass notesnook.garage-layout "garage status lists nodes" || warn notesnook.garage-layout "TODO: could not read 'garage status' (layout assign needed on a fresh install)"
  ls /tank/apps/notesnook/identity/* >/dev/null 2>&1 && pass notesnook.identity-keys "identity signing keys present" || warn notesnook.identity-keys "no files in /tank/apps/notesnook/identity (re-login for all clients if keys are regenerated)"

  # ---- SFTPGo WebDAV (files.nix)
  code=$(hc "$B" "http://127.0.0.1:8090/healthz"); [[ $code == 200 ]] && pass sftpgo.health "/healthz ok" || fail sftpgo.health "HTTP $code"
  code=$(hc "$B" "http://127.0.0.1:8091/" "" -X PROPFIND -H 'Depth: 0' -D "$TMP/h"); [[ $code == 401 ]] && grep -qi 'www-authenticate' "$TMP/h" && pass sftpgo.dav-auth "WebDAV answers and demands authentication" || warn sftpgo.dav-auth "unauthenticated PROPFIND returned $code"
  local wu="" wp=""
  [[ -n ${SMOKE_WEBDAV_USER:-} ]] && wu=$SMOKE_WEBDAV_USER && [[ -r ${SMOKE_WEBDAV_PASS_FILE:-} ]] && wp=$(<"$SMOKE_WEBDAV_PASS_FILE")
  [[ -z $wu ]] && getsec wu files WEBDAV_USER && getsec wp files WEBDAV_PASSWORD
  [[ -n $wp ]] && SEEN+=("$wp")
  if [[ -n $wu && -n $wp ]]; then
    code=$(hc "$B" "https://files.$DOMAIN/dav/" "user = \"$(cq "$wu"):$(cq "$wp")\"" -X PROPFIND -H 'Depth: 1' --resolve "files.$DOMAIN:443:127.0.0.1")
    [[ $code == 207 ]] && pass sftpgo.propfind "PROPFIND through Caddy /dav as the test user: 207 ($(grep -o '<[a-zA-Z:]*response>' "$B" | wc -l) entries)" || fail sftpgo.propfind "PROPFIND as test user returned $code"
  else warn sftpgo.propfind "TODO: no WebDAV test user. Create a restricted user in the SFTPGo admin and put it in sops as files/WEBDAV_USER + files/WEBDAV_PASSWORD (declare in files.nix), or set SMOKE_WEBDAV_USER and SMOKE_WEBDAV_PASS_FILE"; fi

  # ---- Navidrome + Octo (navidrome.nix, octo.nix)
  local nu np salt tok auth ND=http://127.0.0.1:4533
  if getsec nu octo NAVIDROME_USER && getsec np octo NAVIDROME_PASS; then
    salt=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n'); tok=$(printf '%s%s' "$np" "$salt" | md5sum | cut -d' ' -f1)
    q="u=$(printf '%s' "$nu" | jq -sRr @uri)&t=$tok&s=$salt&v=1.16.1&c=smoke&f=json"
    code=$(hc "$B" "$ND/rest/ping.view?$q"); [[ $(jq -r '."subsonic-response".status' "$B" 2>/dev/null) == ok ]] && pass navidrome.ping "Subsonic ping ok (server $(jq -r '."subsonic-response".serverVersion // .["subsonic-response"].version' "$B"))" || fail navidrome.ping "HTTP $code, status $(jq -r '."subsonic-response".status // "?"' "$B" 2>/dev/null)"
    code=$(hc "$B" "$ND/rest/getScanStatus.view?$q"); n=$(jq -r '."subsonic-response".scanStatus.count // 0' "$B" 2>/dev/null)
    (( n > 0 )) && pass navidrome.songs "library has $n media files (scan status count)" || fail navidrome.songs "scan status count = ${n:-0}"
    code=$(hc "$B" "$ND/rest/getRandomSongs.view?size=1&$q"); sid=$(jq -r '."subsonic-response".randomSongs.song[0].id // empty' "$B" 2>/dev/null)
    if [[ -n $sid ]]; then
      code=$(hc "$B" "$ND/rest/stream.view?id=$sid&maxBitRate=64&$q" "" -r 0-8191); sz=$(stat -c %s "$B")
      [[ $code == 200 || $code == 206 ]] && (( sz > 0 )) && pass navidrome.stream "random song streams ($sz bytes): music folder readable by the service" || fail navidrome.stream "stream HTTP $code, $sz bytes"
    else warn navidrome.stream "no random song returned"; fi
    code=$(hc "$B" "http://127.0.0.1:5274/rest/ping.view?$q"); [[ $(jq -r '."subsonic-response".status' "$B" 2>/dev/null) == ok ]] && pass octo.ping "Octo Subsonic ping ok" || fail octo.ping "HTTP $code, status $(jq -r '."subsonic-response".status // "?"' "$B" 2>/dev/null)"
  else
    warn navidrome.ping "TODO: octo/NAVIDROME_USER + NAVIDROME_PASS not readable in /run/secrets"
    code=$(hc "$B" "$ND/rest/ping.view?v=1.16.1&c=smoke&f=json"); [[ $code == 200 ]] && pass navidrome.alive "Navidrome answers unauthenticated ping (status failed expected)" || fail navidrome.alive "HTTP $code"
    code=$(hc "$B" "http://127.0.0.1:5274/rest/ping.view?v=1.16.1&c=smoke&f=json"); [[ $code == 200 ]] && pass octo.alive "Octo answers on 5274" || fail octo.alive "HTTP $code"
  fi
  [[ -n $(find /tank/media/library/music -type f -print -quit 2>/dev/null) ]] && pass navidrome.musicdir "music library has files on disk" || fail navidrome.musicdir "no files in /tank/media/library/music"
  # octo-sonic, yt-dlp shim, bgutil: containers on the homelab network, no published ports
  for pair in "octo-sonic:" "octo-yt-dlp-shim:8080:/health" "bgutil-provider:4416:/ping" "lucida-solver:8080:/"; do
    IFS=: read -r cn port path <<<"$pair"
    ip=$(cip "$cn")
    if [[ -z $port ]]; then warn "http.$cn" "TODO: octo-sonic has no known HTTP health endpoint; container state is checked in ctr.$cn"; continue; fi
    [[ -z $ip ]] && { fail "http.$cn" "no container IP"; continue; }
    if [[ $cn == lucida-solver ]]; then  # "/" proxies lucida.to through FlareSolverr and is slow: a TCP connect is the health check
      if timeout 3 bash -c ">/dev/tcp/$ip/$port" 2>/dev/null; then pass "http.$cn" "port $port accepts connections"; else fail "http.$cn" "no answer on port $port"; fi
      continue
    fi
    code=$(HC_TIMEOUT=10 hc "$B" "http://$ip:$port$path")
    if [[ $code =~ ^2 ]]; then pass "http.$cn" "$path -> $code"
    elif [[ $code != 000 ]]; then warn "http.$cn" "answers (HTTP $code on $path): TODO verify the real health path"
    else fail "http.$cn" "no answer on port $port"; fi
  done

  # ---- cellarr (cellarr.nix): Lidarr-compatible API on 127.0.0.1:8686
  local ck CL=http://127.0.0.1:8686
  if getsec ck lidarr-api LIDARR_API_KEY; then
    H="header = \"X-Api-Key: $(cq "$ck")\""
    code=$(hc "$B" "$CL/api/v1/system/status" "$H"); [[ $code == 200 ]] && pass cellarr.status "system/status ok ($(jq -r '[.appName,.version]|join(" ")' "$B"))" || fail cellarr.status "HTTP $code (API key mismatch?)"
    code=$(hc "$B" "$CL/api/v1/health" "$H"); e=$(jq '[.[]? | select(.type=="error")] | length' "$B" 2>/dev/null)
    [[ $code == 200 ]] && { [[ ${e:-0} == 0 ]] && pass cellarr.health "no health errors ($(jq -r '[.[]?.message]|length' "$B") notices)" || fail cellarr.health "$e health errors: $(jq -r '[.[]? | select(.type=="error") | .source]|join(",")' "$B")"; } || warn cellarr.health "HTTP $code"
    code=$(hc "$B" "$CL/api/v1/downloadclient/testall" "$H" -X POST -H 'Content-Type: application/json' -d '{}')
    if [[ $code == 200 || $code == 400 ]]; then
      tot=$(jq 'length' "$B" 2>/dev/null); badc=$(jq '[.[]? | select(.isValid==false)] | length' "$B" 2>/dev/null)
      [[ ${tot:-0} -gt 0 && ${badc:-1} == 0 ]] && pass cellarr.clients "all $tot download clients test healthy (qBittorrent/slskd through the VPN ns)" || fail cellarr.clients "$badc of ${tot:-0} download clients failing: $(jq -r '[.[]? | select(.isValid==false) | .id|tostring]|join(",")' "$B" 2>/dev/null)"
    else warn cellarr.clients "downloadclient/testall HTTP $code: TODO verify endpoint in cellarr"; fi
    code=$(hc "$B" "$CL/api/v1/queue/status" "$H"); [[ $code == 200 ]] && { er=$(jq -r '(.errors // 0) + (.unknownErrors // 0)' "$B"); [[ $er == 0 ]] && pass cellarr.queue "import queue has no errors" || warn cellarr.queue "$er queue items in error state (stuck imports?)"; }
  else warn cellarr.status "TODO: lidarr-api/LIDARR_API_KEY not readable"; fi
  code=$(hc "$B" "http://127.0.0.1:7476/" ); [[ $code =~ ^(200|30[1237]|401)$ ]] && pass qui.http "qui answers on 7476 ($code)" || fail qui.http "HTTP $code"

  # ---- Dashboard (dashboard.nix): backend 127.0.0.1:8097, forward auth + admin-group check
  local DH=http://127.0.0.1:8097
  code=$(hc "$B" "$DH/api"); [[ $code == 403 ]] && pass dash.no-group "backend refuses requests without the admin group ($code)" || fail dash.no-group "backend /api without headers returned $code (expected 403)"
  code=$(hc "$B" "$DH/api" "" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: users|authentik Adminsx'); [[ $code == 403 ]] && pass dash.wrong-group "non-admin group list refused ($code)" || fail dash.wrong-group "non-admin groups got HTTP $code"
  code=$(hc "$B" "$DH/api" "" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: users|authentik Admins'); [[ $code == 200 ]] && jq -e '.cpu != null and (.disks|type=="array")' "$B" >/dev/null 2>&1 && pass dash.api "/api returns JSON for an admin header" || fail dash.api "/api with admin header: HTTP $code"
  code=$(hc "$B" "$DH/api" "" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins'); jq -e '(.storage.apps|length) > 0 and (.storage.pools|length) > 0' "$B" >/dev/null 2>&1 && pass dash.storage "/api has storage data (datasets, pools)" || fail dash.storage "/api storage data missing (zfs list as the dashboard user?)"
  code=$(hc "$B" "$DH/api" "" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins'); jq -e '(.disk_io|length) > 0 and (.top_io|type=="array")' "$B" >/dev/null 2>&1 && pass dash.io "/api has per-disk and per-service I/O" || fail dash.io "/api disk_io/top_io missing"
  code=$(hc "$B" "$DH/api/leaks"); [[ $code == 403 ]] && pass dash.leaks-auth "upstream drafts card needs the admin group ($code)" || fail dash.leaks-auth "/api/leaks without headers returned $code (expected 403)"
  code=$(hc "$B" "$DH/api/leaks" "" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins'); [[ $code == 200 ]] && jq -e '.drafts|type=="array"' "$B" >/dev/null 2>&1 && pass dash.leaks "/api/leaks returns the drafts list for an admin header" || fail dash.leaks "/api/leaks with admin header: HTTP $code (leakwatch library on the dashboard PYTHONPATH?)"
  code=$(hc "$B" "$DH/api/leaks/post" "" -X POST -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins' -H 'Content-Type: application/json' -H 'Origin: https://evil.example' -d '{"id":"x"}'); [[ $code == 403 ]] && pass dash.leaks-csrf "Post with a foreign Origin refused ($code)" || fail dash.leaks-csrf "foreign-origin leak POST got HTTP $code"
  code=$(hc "$B" "$DH/api/trials" "" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins'); [[ $code == 200 ]] && jq -e '.images|type=="array"' "$B" >/dev/null 2>&1 && pass dash.trials "/api/trials returns JSON for an admin header" || fail dash.trials "/api/trials HTTP $code"
  code=$(hc "$B" "$DH/trials/img/1/view/..%2f..%2fmanifest.json" "" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins' --path-as-is); [[ $code == 404 ]] && pass dash.trials-path "trial file path traversal refused ($code)" || fail dash.trials-path "traversal probe got HTTP $code"
  code=$(hc "$B" "$DH/trials/img/1/view/original.ov.jpg"); [[ $code == 403 ]] && pass dash.trials-auth "trial media needs the admin group ($code)" || fail dash.trials-auth "trial media without headers got HTTP $code"
  code=$(hc "$B" "$DH/api/complaints" "" -X POST -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins' -H 'Content-Type: application/json' -H 'Origin: https://evil.example' -d '{}'); [[ $code == 403 ]] && pass dash.csrf "POST with a foreign Origin refused ($code)" || fail dash.csrf "foreign-origin POST got HTTP $code"
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve "dash.$DOMAIN:443:127.0.0.1" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins' "https://dash.$DOMAIN/api" 2>/dev/null)
  [[ $code =~ ^(30[1237]|401)$ ]] && pass dash.spoof "forged admin headers from outside do not reach the backend ($code)" || fail dash.spoof "forged admin headers on https://dash.$DOMAIN/api got HTTP $code"

  # ---- qBittorrent (qbittorrent.nix; in the VPN namespace)
  local QB=http://$NS_ADDR:8080 qu=travis qp
  code=$(hc "$B" "$QB/api/v2/app/version" ""); 
  if getsec qp qbittorrent-webui QBITTORRENT_PASSWORD; then
    : >"$TMP/cj"
    code=$(printf 'url = "%s/api/v2/auth/login"\nheader = "Referer: %s"\ndata-urlencode = "username=%s"\ndata-urlencode = "password=%s"\n' "$QB" "$QB" "$(cq "$qu")" "$(cq "$qp")" \
      | curl -sS -K - -c "$TMP/cj" -o "$B" -w '%{http_code}' --max-time 15 2>/dev/null || true)
    if [[ $code =~ ^(200|204)$ ]] && grep -q SID "$TMP/cj"; then
      v=$(curl -sS -b "$TMP/cj" -H "Referer: $QB" --max-time 10 "$QB/api/v2/app/version" 2>/dev/null)
      pass qbit.login "WebUI login ok, version ${v:-?}"
      ti=$(curl -sS -b "$TMP/cj" -H "Referer: $QB" --max-time 10 "$QB/api/v2/transfer/info" 2>/dev/null)
      cs=$(jq -r .connection_status <<<"$ti" 2>/dev/null); [[ $cs == connected ]] && pass qbit.connection "BitTorrent connection_status connected" || warn qbit.connection "connection_status: ${cs:-?} (port forward 42399 open?)"
      lp=$(curl -sS -b "$TMP/cj" -H "Referer: $QB" --max-time 10 "$QB/api/v2/app/preferences" 2>/dev/null | jq -r .listen_port 2>/dev/null); [[ $lp == 42399 ]] && pass qbit.port "listen_port 42399 (AirVPN forwarded port)" || warn qbit.port "listen_port ${lp:-?} (expected 42399)"
    else fail qbit.login "login failed (HTTP $code); WebUI reachable at namespace address? $([[ $code == 000 ]] && echo no || echo yes)"; fi
  else warn qbit.login "TODO: qbittorrent-webui/QBITTORRENT_PASSWORD not readable"; [[ $code != 000 ]] && pass qbit.http "WebUI answers (HTTP $code)" || fail qbit.http "no answer at $QB"; fi

  # ---- slskd (slskd.nix)
  local SL=http://$NS_ADDR:5030 su sp sk
  code=$(hc "$B" "$SL/health"); [[ $code == 200 ]] && pass slskd.health "/health 200" || warn slskd.health "/health HTTP $code"
  tokh=""
  if getsec su slskd SLSKD_WEB_USERNAME && getsec sp slskd SLSKD_WEB_PASSWORD; then
    code=$(hc "$B" "$SL/api/v0/session" "header = \"Content-Type: application/json\"
data = \"{\\\"username\\\":\\\"$(cq "$su")\\\",\\\"password\\\":\\\"$(cq "$sp")\\\"}\""); tk=$(jq -r .token "$B" 2>/dev/null)
    [[ $code == 200 && -n $tk && $tk != null ]] && { SEEN+=("$tk"); tokh="header = \"Authorization: Bearer $tk\""; }
  fi
  if [[ -z $tokh ]] && getsec sk slskd SLSKD_API_KEY; then tokh="header = \"X-API-Key: $(cq "$sk")\""; fi
  if [[ -n $tokh ]]; then
    code=$(hc "$B" "$SL/api/v0/server" "$tokh")
    if [[ $code == 200 ]]; then
      cn=$(jq -r '.isConnected' "$B"); lg=$(jq -r '.isLoggedIn' "$B"); stt=$(jq -r '.state' "$B")
      [[ $cn == true && $lg == true ]] && pass slskd.soulseek "connected and logged in to the Soulseek server ($stt)" || fail slskd.soulseek "Soulseek state: $stt (connected=$cn loggedIn=$lg)"
    else fail slskd.api "API HTTP $code (web login / API key)"; fi
  else warn slskd.api "TODO: could not authenticate to the slskd API (secrets slskd/*)"; fi

  # ---- FlareSolverr, beets
  code=$(hc "$B" "http://127.0.0.1:8191/health"); [[ $code == 200 ]] && pass flaresolverr.health "/health 200" || fail flaresolverr.health "HTTP $code"

  # ---- Prowlarr (prowlarr.nix): API key from its config.xml (never printed), health issues counted
  local pk
  pk=$(sed -n 's:.*<ApiKey>\([^<]*\)</ApiKey>.*:\1:p' /var/lib/prowlarr/config.xml 2>/dev/null | head -1)
  if [[ -z $pk ]]; then warn prowlarr.api "TODO: no ApiKey in /var/lib/prowlarr/config.xml yet (service never started?)"
  else
    SEEN+=("$pk")
    code=$(hc "$B" "http://$NS_ADDR:9696/api/v1/health" "header = \"X-Api-Key: $(cq "$pk")\"")
    if [[ $code == 200 ]]; then
      nh=$(jq 'length' "$B" 2>/dev/null); ne=$(jq '[.[]|select(.type=="error")]|length' "$B" 2>/dev/null)
      [[ ${nh:-0} == 0 ]] && pass prowlarr.api "/api/v1/health 200, no health issues" || warn prowlarr.api "/api/v1/health 200 but ${nh} health issue(s), ${ne:-0} error(s) (indexers failing, proxy or application unreachable); see docs/prowlarr.md"
    else fail prowlarr.api "/api/v1/health HTTP $code at the namespace address"; fi
  fi
  cfgf=$(systemctl cat beets-import 2>/dev/null | grep -oE -- '--config [^ ]+' | head -1 | cut -d' ' -f2); beetbin=$(systemctl cat beets-import 2>/dev/null | grep -oE '/nix/store/[^ ]*/bin/beet' | head -1)
  if [[ -x $beetbin && -n $cfgf ]]; then
    v=$(runuser -u media -- env BEETSDIR=/tank/apps/beets/state "$beetbin" --config "$cfgf" version 2>&1 | head -1)
    [[ $v == beets* ]] && pass beets.bin "$v" || fail beets.bin "beet version failed: $v"
    if [[ -r /tank/apps/beets/library.db ]]; then
      st=$(runuser -u media -- env BEETSDIR=/tank/apps/beets/state "$beetbin" --config "$cfgf" stats 2>&1 | awk '/^Tracks:/{print $2}')
      [[ -n $st ]] && pass beets.db "library.db readable, tracks: $st" || warn beets.db "library.db exists but 'beet stats' failed"
    else warn beets.db "no /tank/apps/beets/library.db yet (created by the first import)"; fi
  else warn beets.bin "TODO: could not locate the beet binary/config from beets-import.service"; fi
}

# ============================================================================ VPN
ns_exec() { ip netns exec "$NS" "$@"; }
sec_vpn() {
  hdr "VPN confinement (modules/apps/music/vpn.nix, qbittorrent.nix, slskd.nix)"
  [[ $(systemctl is-active "$NS" 2>/dev/null) == active ]] && pass vpn.unit "$NS.service active" || { fail vpn.unit "$NS.service $(systemctl is-active $NS)"; return; }
  ip netns list 2>/dev/null | grep -qw "$NS" || { fail vpn.ns "network namespace $NS missing"; return; }
  local wgif; wgif=$(ns_exec ip -o link show type wireguard 2>/dev/null | awk -F': ' 'NR==1{print $2}' | cut -d@ -f1)
  [[ -n $wgif ]] && pass vpn.wg "wireguard interface $wgif inside $NS" || { fail vpn.wg "no wireguard interface in $NS"; return; }
  if have wg; then
    hs=$(ns_exec wg show "$wgif" latest-handshakes 2>/dev/null | awk '{print $2}' | sort -n | tail -1)
    if [[ -n $hs && $hs != 0 ]] && (( now - hs < 180 )); then pass vpn.handshake "latest WireGuard handshake $(human_age $((now-hs))) ago"
    else warn vpn.handshake "handshake ${hs:+$(human_age $((now-hs))) ago}${hs:-never} (stale > 3 min; PersistentKeepalive=15 expects fresh)"; fi
  else warn vpn.handshake "TODO: wg binary not available"; fi
  # public IPs
  local hip nip org
  hip=$(curl -sS --max-time 15 https://ipinfo.io/ip 2>/dev/null); nip=$(ns_exec curl -sS --max-time 20 https://ipinfo.io/ip 2>/dev/null)
  if [[ ! $hip =~ ^[0-9.]+$ ]]; then warn vpn.ip "could not determine the host public IP"
  elif [[ ! $nip =~ ^[0-9.]+$ ]]; then fail vpn.ip "no internet from inside $NS (tunnel down?)"
  elif [[ $hip == "$nip" ]]; then fail vpn.ip "LEAK: namespace public IP equals the host public IP ($(mask_ip "$hip"))"
  else
    pass vpn.ip "namespace egress $(mask_ip "$nip") differs from host egress $(mask_ip "$hip")"
    if (( SCHEDULED )); then skip vpn.airvpn "not run in --scheduled mode (third-party lookups)"; else
    av=$(ns_exec curl -sS --max-time 15 https://airvpn.org/api/whatismyip/ 2>/dev/null | jq -r '.airvpn // empty' 2>/dev/null)
    org=$(ns_exec curl -sS --max-time 15 https://ipinfo.io/org 2>/dev/null)
    if [[ $av == true ]]; then pass vpn.airvpn "airvpn.org confirms the namespace exit is an AirVPN server"
    elif grep -qiE 'air ?vpn' <<<"$org"; then pass vpn.airvpn "ASN/org looks like AirVPN ($org)"
    else warn vpn.airvpn "TODO: could not confirm AirVPN ownership (airvpn.org API answer '${av:-none}', org '${org:-none}')"; fi
    fi
  fi
  # DNS
  local rc; rc=$(ns_exec cat /etc/resolv.conf 2>/dev/null | awk '/^nameserver/{print $2}' | paste -sd' ')
  [[ $rc == 10.128.0.1 ]] && pass vpn.dns-conf "resolver in $NS is only the VPN's (10.128.0.1)" || fail vpn.dns-conf "resolv.conf in $NS: ${rc:-empty} (expected 10.128.0.1 only)"
  ns_exec ip route get 10.128.0.1 2>/dev/null | grep -q "dev $wgif" && pass vpn.dns-route "VPN resolver routed through $wgif" || fail vpn.dns-route "route to the VPN resolver does not use $wgif"
  ns_exec getent ahostsv4 example.com >/dev/null 2>&1 && pass vpn.dns-resolve "name resolution works inside $NS" || fail vpn.dns-resolve "DNS lookup inside $NS failed"
  local gw; gw=$(ip -4 route show default | awk '{print $3; exit}')
  if [[ -n $gw ]]; then
    r=$(ns_exec timeout 4 bash -c "exec 3<>/dev/udp/$gw/53; printf '\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01' >&3; timeout 3 head -c 12 <&3 | wc -c" 2>/dev/null)
    [[ ${r:-0} -gt 0 ]] && fail vpn.dns-leak "LEAK: the LAN gateway answers DNS queries from inside $NS" || pass vpn.dns-leak "LAN resolver ($(mask_ip "$gw")) not reachable from $NS"
  fi
  # processes
  local u pid cg bad
  for u in qbittorrent slskd; do
    pid=$(sd "$u" MainPID)
    if [[ -z $pid || $pid == 0 ]]; then fail "vpn.proc.$u" "service not running"; continue; fi
    cg=$(sd "$u" ControlGroup); bad=0; tot=0
    for p in $(cat "/sys/fs/cgroup$cg/cgroup.procs" 2>/dev/null); do
      ((tot++)); [[ $(ip netns identify "$p" 2>/dev/null) == "$NS" ]] || ((bad++))
    done
    (( tot > 0 && bad == 0 )) && pass "vpn.proc.$u" "all $tot processes run inside $NS (net ns inode $(readlink /proc/$pid/ns/net | tr -dc 0-9))" || fail "vpn.proc.$u" "$bad of $tot processes NOT in $NS (host ns inode $(readlink /proc/self/ns/net | tr -dc 0-9))"
  done
  ns_exec ss -H -tlnp 2>/dev/null | awk '{print $4}' | grep -qE ':8080$' && ns_exec ss -H -tlnp | awk '{print $4}' | grep -qE ':5030$' && pass vpn.listen "qBittorrent 8080 and slskd 5030 listen inside $NS" || fail vpn.listen "expected listeners 8080/5030 not found inside $NS"
  ss -H -tlnp | grep -v '"crowdsec"' | awk '{print $4}' | grep -qE ':(8080|5030)$' && warn vpn.host-listen "something listens on host port 8080/5030 outside the namespace (portMappings DNAT is normal; a real listener is not)" || pass vpn.host-listen "no host-namespace listener on 8080/5030"
  for p in 42399 6874; do
    ns_exec ss -H -tlnp 2>/dev/null | awk '{print $4}' | grep -qE ":$p\$" && pass "vpn.port.$p" "forwarded port $p listening inside $NS" || warn "vpn.port.$p" "nothing listening on $p inside $NS"
  done

  if (( DO_KILLSWITCH )); then killswitch "$wgif" "$nip"
  else skip vpn.killswitch "not run (opt-in: --vpn-killswitch; takes the VPN link down for about a minute)"; fi
}

killswitch() {
  local wg=$1 before=$2 t i ok dur
  [[ $before =~ ^[0-9.]+$ ]] || { fail vpn.killswitch "cannot run: namespace has no working egress before the test"; return; }
  KS_WG=$wg; KS_ROUTES=$( { ip -n "$NS" -4 route show default; ip -n "$NS" -6 route show default; } 2>/dev/null ); KS_ACTIVE=1
  echo "     (kill-switch test: bringing $wg down inside $NS)"
  ip -n "$NS" link set "$wg" down; sleep 3
  during=$(ns_exec curl -sS --max-time 8 https://ipinfo.io/ip 2>/dev/null)
  during2=$(ns_exec curl -sS --max-time 8 --noproxy '*' http://1.1.1.1/ -o /dev/null -w '%{http_code}' 2>/dev/null)
  if [[ -z $during && ( -z $during2 || $during2 == 000 ) ]]; then pass vpn.ks-blocked "with the tunnel down, the namespace has no internet (no leak path)"
  else fail vpn.ks-blocked "LEAK: namespace still reached the internet with $wg down (ip='${during:+$(mask_ip "$during")}', http=$during2)"; fi
  ip -n "$NS" link set "$wg" up
  while read -r r; do [[ -n $r ]] && ip -n "$NS" route replace $r 2>/dev/null; done <<<"$KS_ROUTES"
  ok=""; for i in $(seq 1 30); do sleep 3; after=$(ns_exec curl -sS --max-time 6 https://ipinfo.io/ip 2>/dev/null); [[ $after =~ ^[0-9.]+$ ]] && { ok=1; dur=$((i*3)); break; }; done
  KS_ACTIVE=""
  if [[ -n $ok && $after == "$before" ]]; then pass vpn.ks-recover "tunnel recovered after link up and route restore in about ${dur}s, same exit IP"
  elif [[ -n $ok ]]; then pass vpn.ks-recover "tunnel recovered in about ${dur}s (exit IP changed to $(mask_ip "$after"))"
  else
    warn vpn.ks-recover "no traffic after link up; restarting $NS.service to recover"
    systemctl restart "$NS.service"; sleep 15
    after=$(ns_exec curl -sS --max-time 15 https://ipinfo.io/ip 2>/dev/null)
    [[ $after =~ ^[0-9.]+$ ]] && warn vpn.ks-restart "recovered only after restarting $NS.service (qbittorrent/slskd were restarted with it)" || fail vpn.ks-restart "still no egress after restarting $NS.service"
  fi
}

# ============================================================================ TIMERS
sec_timers() {
  hdr "Retention and self-healing timers (modules/apps/music/reapers.nix, retention.nix, beets.nix)"
  timer_check timer.storage-scan homelab-storage-scan 100800        # daily ~04:00 (dashboard storage card)
  # log watcher + auto-fix (modules/base/log-watcher.nix, docs/log-watcher.md)
  have homelab-agent-run && pass agent.wrapper "homelab-agent-run present (backend: $(grep -o 'backend=[a-z]*' "$(command -v homelab-agent-run)" | head -1 | cut -d= -f2))" || warn agent.wrapper "homelab-agent-run missing (modules/base/agent.nix)"
  # Opus library (modules/apps/music/opus.nix, docs/music-opus.md)
  if systemctl cat music-opus-convert.timer >/dev/null 2>&1; then
    timer_check timer.music-opus-convert music-opus-convert 7200      # every 30 min; skipped while the library path is no mountpoint
    ds=$(zfs list -H -o name,mountpoint tank/media/music 2>/dev/null)
    [[ -n $ds ]] && pass music.dataset "tank/media/music: ${ds##*$'\t'}, $(zfs list -H -o used tank/media/music)" || fail music.dataset "dataset tank/media/music missing (music-dataset.service)"
    if [[ -e /var/lib/music-migration/transcode-complete ]]; then pass music.transcode "transcode finished: $(cat /var/lib/music-migration/transcode-complete)"
    elif systemctl is-active --quiet music-migration-transcode; then pass music.transcode "transcode running: $(jq -r '"seen \(.seen) converted \(.converted) copied \(.copied) failed \(.failed)"' /var/lib/music-opus/progress.json 2>/dev/null)"
    else warn music.transcode "transcode neither running nor complete (journalctl -u music-migration-transcode)"; fi
    n=$(wc -l < /var/lib/music-opus/errors.txt 2>/dev/null || echo 0); mf=$(sed -nE 's/.* failed=([0-9]+).*/\1/p' /var/lib/music-migration/transcode-complete 2>/dev/null | head -1)
    (( n == 0 && ${mf:-0} == 0 )) && pass music.errors "no conversion errors" || warn music.errors "${mf:-0} files failed the migration transcode (copied as-is), $n entries in /var/lib/music-opus/errors.txt (owner decides: owner/agent re-converts or accepts)"
    journalctl -u music-dataset -b --no-pager -o cat 2>/dev/null | grep -q 'CUTOVER PENDING' && warn music.cutover "music-dataset: cutover pending (docs/music-cutover.md step 3)"
    (( MIG )) && [[ -e /var/lib/music-migration/transcode-complete ]] && warn music.cutover "transcode finished but the migration is still active: new downloads stay invisible until the cutover (docs/music-cutover.md)"
  fi
  timer_check timer.log-watcher homelab-log-watcher 900             # every 3 min
  smoke_fresh
  update_checks

  # leak watch (modules/base/leakwatch.nix, docs/leakwatch.md)
  if systemctl cat homelab-leakwatch.timer >/dev/null 2>&1; then
    timer_check timer.leakwatch homelab-leakwatch 1800               # every 10 min
    ls_age=$(( now - $(stat -c %Y /var/lib/homelab-leakwatch/samples.jsonl 2>/dev/null || echo 0) ))
    (( ls_age < 1800 )) && pass leakwatch.store "memory samples fresh ($(human_age $ls_age) old, $(wc -l < /var/lib/homelab-leakwatch/samples.jsonl) points)" || fail leakwatch.store "memory sample store missing or stale (journalctl -u homelab-leakwatch)"
    homelab-leakwatch status >/dev/null 2>&1 && pass leakwatch.cli "homelab-leakwatch status works" || warn leakwatch.cli "homelab-leakwatch status failed"
    n=$(jq 'length' /var/lib/homelab-leakwatch/flags.json 2>/dev/null || echo 0); (( n == 0 )) && pass leakwatch.flags "no unit flagged for a memory leak" || pass leakwatch.flags "$n unit(s) flagged for a leak, handled by homelab-leakdiag (homelab-leakwatch status; dashboard card Upstream drafts)"
  else warn leakwatch.timer "homelab-leakwatch.timer not defined (homelab.leakwatch.enable = false?)"; fi
  if systemctl cat homelab-autofix.service >/dev/null 2>&1; then
    local ar; ar=$(sd homelab-autofix.service Result)
    pass logwatcher.autofix "homelab-autofix.service present (last result ${ar:-never run}; queue: $(ls /var/lib/homelab-autofix/queue 2>/dev/null | wc -l) waiting)"
  else
    warn logwatcher.autofix "homelab-autofix.service not defined (homelab.logWatcher.autofix.enable = false?)"
  fi
  if [[ -d /var/log/journal/$(cat /etc/machine-id 2>/dev/null) ]]; then
    pass logwatcher.journal "journald is persistent: $(journalctl --disk-usage 2>/dev/null | sed 's/^Archived and active journals take up //; s/ in the file system.*//') on disk, $(journalctl --list-boots --no-pager 2>/dev/null | wc -l) boot(s) of history"
  else
    fail logwatcher.journal "journald is not persistent (no /var/log/journal): agents have no history after a reboot"
  fi
  [[ -f /var/lib/homelab-log-watcher/state.json ]] && pass logwatcher.state "watcher state present (cursor kept between runs)" || warn logwatcher.state "no watcher state yet (first run baselines the journal)"
  timer_check timer.seed-reaper seed-reaper 100800                 # daily 05:40
  timer_check timer.soulseek-cleanup soulseek-cleanup 100800       # daily 04:30
  timer_check timer.qbit-stalled-reaper qbit-stalled-reaper 3600   # every 15 min
  timer_check timer.qbit-dead-pruner qbit-dead-pruner 5400         # every 30 min
  timer_check timer.qbit-protected-forcestart qbit-protected-forcestart 3600
  timer_check timer.lidarr-slskd-stale-reaper lidarr-slskd-stale-reaper 5400
  timer_check timer.lidarr-search-sniper lidarr-search-sniper 7200
  timer_check timer.beets-import beets-import 5400                 # skipped quietly on an empty inbox
  for j in seed-reaper soulseek-cleanup qbit-stalled-reaper qbit-dead-pruner lidarr-slskd-stale-reaper; do
    e=$(journalctl -u "$j.service" -n 40 --no-pager -o cat 2>/dev/null | grep -ciE 'traceback|login failed|error|exception')
    (( e > 0 )) && warn "log.$j" "$e error-looking lines in the last runs: journalctl -u $j" || pass "log.$j" "no errors in the last runs"
  done
  grep -q 'APPLIED' <(journalctl -u seed-reaper.service -n 60 --no-pager -o cat 2>/dev/null) && pass retention.seed-apply "seed-reaper runs with APPLY=1 (removal enabled; policy 14 days seeding, 30 on protected)" \
    || { if systemctl show seed-reaper.service -p Environment --value 2>/dev/null | grep -qw 'APPLY=1' && [[ $(systemctl is-active seed-reaper.timer 2>/dev/null) != active ]]; then
           warn retention.seed-apply "off by design: seed-reaper.timer is not started while homelab.music.migration.active (library writers paused); the unit is configured with APPLY=1"
         else warn retention.seed-apply "no 'APPLIED' line in recent seed-reaper output (not run yet, or dry-run; unit APPLY=1: $(systemctl show seed-reaper.service -p Environment --value 2>/dev/null | grep -qw 'APPLY=1' && echo yes || echo NO), timer: $(systemctl is-active seed-reaper.timer 2>/dev/null))"; fi; }
  n=$(find /tank/media/downloads/soulseek -mindepth 1 -type f ! -path '*/incomplete/*' -links +1 -mmin +720 2>/dev/null | wc -l)
  (( n == 0 )) && pass retention.soulseek "no hardlink-imported Soulseek files older than 12h left behind" || fail retention.soulseek "$n imported soulseek files (links>1) older than 12h still on disk: soulseek-cleanup not working"
  n=$(find /tank/media/downloads/soulseek -mindepth 1 -type f ! -path '*/incomplete/*' -mtime +30 2>/dev/null | wc -l)
  (( n == 0 )) && pass retention.soulseek-old "no Soulseek files older than 30 days" || fail retention.soulseek-old "$n Soulseek files older than 30 days"
  warn retention.seed-14d "TODO: 14-day seeding cannot be proven by a snapshot; check qBittorrent for imported (nlink>1) music torrents older than 14 days (docs/testing.md manual item)"
}

# ============================================================================ BACKUP
sec_backup() {
  hdr "Backups (modules/apps/postgres.nix)"
  local db a f
  for db in immich vaultwarden authentik; do
    timer_check "backup.timer.$db" "postgresqlBackup-$db" 100800
    f=/tank/backups/postgres/$db.sql.zstd
    if [[ -s $f ]]; then
      a=$(( now - $(stat -c %Y "$f") ))
      if (( a > 180000 )); then fail "backup.dump.$db" "newest dump is $(human_age $a) old"
      elif (( a > 100800 )); then warn "backup.dump.$db" "newest dump is $(human_age $a) old (nightly 02:30)"
      else
        if have zstd && zstd -tq "$f" 2>/dev/null; then pass "backup.dump.$db" "dump $(human_age $a) old, $(du -h "$f" | cut -f1), zstd integrity ok"
        elif have zstd; then fail "backup.dump.$db" "dump is corrupt (zstd -t failed)"
        else pass "backup.dump.$db" "dump $(human_age $a) old, $(du -h "$f" | cut -f1) (zstd not available for integrity test)"; fi
      fi
    elif [[ -z $(systemctl show "postgresqlBackup-$db" -p InactiveExitTimestamp --value 2>/dev/null) ]]; then
      warn "backup.dump.$db" "no dump yet: the service has not run since boot (first run at 02:30); re-check after it"
    else fail "backup.dump.$db" "no dump at /tank/backups/postgres/$db.sql.zstd"; fi
  done
}

# ============================================================================ GAMING
sec_gaming() {
  hdr "Game streaming (modules/apps/gaming.nix, docs/gaming.md)"
  local st gp ss p fw lan_ip j
  systemctl is-active --quiet podman.socket && pass gaming.socket "podman.socket active (Wolf's Docker API)" || fail gaming.socket "podman.socket not active"
  st=$(cstate wolf)
  if [[ $st == running* ]]; then pass gaming.wolf "container wolf running (restarts ${st#* })"; else fail gaming.wolf "container wolf is ${st:-missing}"; fi
  if [[ $st == running* ]]; then
    if podman exec wolf sh -c 'test -r /dev/dri/renderD128 && LIBVA_DRIVER_NAME=radeonsi vainfo --display drm --device /dev/dri/renderD128 2>&1 | grep -q "VAProfileH264.*EncSlice"' 2>/dev/null; then
      pass gaming.gpu "GPU visible in Wolf, VA-API H.264 encode available (radeonsi)"
    else fail gaming.gpu "no render node or no VA-API encode inside the wolf container"; fi
    journalctl -u podman-wolf -b --no-pager 2>/dev/null | grep -q "Using h264 encoder: va" \
      && pass gaming.encoder "Wolf selected the VA-API H.264 encoder" || warn gaming.encoder "no 'Using h264 encoder: va' line in this boot's log (restarted recently?)"
    [[ -S /run/wolf/wolf.sock ]] && curl -s --max-time 5 --unix-socket /run/wolf/wolf.sock http://localhost/api/v1/sessions | grep -q '"success":true' \
      && pass gaming.api "Wolf API socket answers" || fail gaming.api "Wolf API socket /run/wolf/wolf.sock does not answer"
  fi
  ss=$(ss -H -tulnp 2>/dev/null | awk '{print $1, $5}')
  gp=""; for p in $GAMING_TCP; do grep -qE "^tcp .*:$p\$" <<<"$ss" || gp+=" tcp/$p"; done
  for p in 47999 48200; do grep -qE "^udp .*:$p\$" <<<"$ss" || gp+=" udp/$p"; done
  [[ -z $gp ]] && pass gaming.ports "Wolf listening on tcp $GAMING_TCP and udp 47999/48200" || fail gaming.ports "not listening:$gp"
  fw=$(nft list table inet nixos-fw 2>/dev/null)
  if grep -E 'iifname "?en\*"?' <<<"$fw" | grep -q 47989 && ! grep -E '47989|47984|48010|47999|48100|48200' <<<"$fw" | grep -E 'accept' | grep -qvE 'iifname|iif '; then
    pass gaming.lan-only "Moonlight ports are accepted on en* only, not on all interfaces"
  else fail gaming.lan-only "Moonlight ports missing from en* rules or open on every interface"; fi
  lan_ip=${SMOKE_LAN_IP:-$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')}
  if [[ -n $lan_ip ]]; then
    [[ $(hc "$B" "http://$lan_ip:47989/serverinfo") == 200 ]] && pass gaming.serverinfo "Moonlight serverinfo answers on the LAN address" || fail gaming.serverinfo "no answer on $(mask_ip "$lan_ip"):47989"
  else skip gaming.serverinfo "LAN address not found (set SMOKE_LAN_IP)"; fi
  for p in /srv/apps/wolf /tank/games; do mountpoint -q "$p" && pass "gaming.mount.${p//\//_}" "$p mounted ($(zfs get -H -o value used "$(findmnt -n -o SOURCE "$p")" 2>/dev/null) used)" || fail "gaming.mount.${p//\//_}" "$p not mounted"; done
  systemctl is-active --quiet homelab-gaming-watch && pass gaming.watch "homelab-gaming-watch active" || fail gaming.watch "homelab-gaming-watch not active"
  j=/run/homelab-gaming/status.json
  if [[ -r $j ]] && (( now - $(stat -c %Y "$j") < 60 )); then
    pass gaming.status "status.json fresh: $(grep -oE '"(active|gaming_mode)": (true|false)' "$j" | tr '\n' ' ')"
    grep -q '"active": false' "$j" && grep -q '"gaming_mode": true' "$j" && warn gaming.mode-stuck "gaming mode is on without a session (watcher grace is 90 s; manual mode shows manual_until)"
  else fail gaming.status "$j missing or older than 60 s"; fi
  systemctl is-active --quiet homelab-wolf-pin && pass gaming.wolf-pin "homelab-wolf-pin active (Moonlight pairing link helper)" || fail gaming.wolf-pin "homelab-wolf-pin not active"
  local B2; B2=$(mktemp); local c1 c2
  c1=$(hc "$B2" "http://127.0.0.1:8097/moonlight-pin" "" -H 'X-Authentik-Username: smoke' -H 'X-Authentik-Groups: authentik Admins')
  c2=$(hc "$B2" "http://127.0.0.1:8097/moonlight-pin")
  rm -f "$B2"
  [[ $c1 =~ ^(200|302)$ && $c2 == 403 ]] && pass gaming.pin-route "/moonlight-pin $c1 for admin, $c2 without headers" || fail gaming.pin-route "/moonlight-pin admin=$c1 (want 200/302), no headers=$c2 (want 403)"
  [[ -d /srv/apps/wolf/Steam/.local/share/Steam/userdata || -n $(ls -d /srv/apps/wolf/*/Steam/.local/share/Steam/userdata /srv/apps/wolf/*/*/Steam/.local/share/Steam/userdata 2>/dev/null) ]] \
    && pass gaming.steam-login "Steam has a logged-in user in the persistent state" || warn gaming.steam-login "no Steam login yet (owner: first streamed session, docs/gaming.md)"
}

# ============================================================================ MIGRATION PARITY
# Config that lived OUTSIDE the migrated databases on the old cluster (config files, env, Authentik
# wiring) and is therefore only present if a module re-creates it. The check that was missing when
# Immich lost "Sign in with Authentik": a restored database says nothing about these. Map of where
# each app's configuration lives: docs/migration-data-map.md ("Migration parity").
# authz_flow NAME URL: GET an Authentik authorize URL; success is a 302 into an /if/flow/ page.
# A provider with the wrong redirect URI answers 400 "Redirect URI Error" instead.
authz_flow() {
  local name=$1 url=$2 code
  code=$(HC_TIMEOUT=15 hc "$B" "$url" "" --resolve "authentik.$DOMAIN:443:127.0.0.1" -D "$TMP/h")
  if [[ $code =~ ^30[12]$ && $(loc) == */if/flow/* ]]; then pass "$name.flow" "authorize -> Authentik authentication flow (no redirect-URI error)"
  elif grep -qi 'redirect uri error' "$B" 2>/dev/null; then fail "$name.flow" "Authentik answers 'Redirect URI Error': provider redirect URIs do not match the app's current hostname"
  else fail "$name.flow" "authorize URL returned HTTP $code (location: $(loc | sed -E 's/\?.*//'))"; fi
}
sec_rea() {
  hdr "Reverse engineering, REA (modules/base/rea.nix, docs/rea.md)"
  local bin=/run/current-system/sw/bin/rea pj=/var/lib/rea/current/lib/node_modules/rea-agents/package.json v out
  if [[ ! -x $bin ]]; then skip rea.install "off by design: homelab.rea is not enabled (no $bin)"; return; fi
  if [[ -r $pj ]]; then
    v=$(jq -r .version "$pj" 2>/dev/null)
    pass rea.install "rea-agents ${v:-unknown version} installed in /var/lib/rea/current"
  elif systemctl is-failed --quiet rea-install; then
    fail rea.install "rea-install.service failed and $pj is missing (journalctl -u rea-install)"
  else warn rea.install "$pj missing, rea-install has not finished or has not run yet (journalctl -u rea-install)"; fi
  if systemctl is-failed --quiet rea-register; then fail rea.register "rea-register.service failed (journalctl -u rea-register; HOMELAB_RESULT line shows failed users)"
  else pass rea.register "rea-register.service not failed"; fi
  out=$(timeout 60 "$bin" doctor --json 2>/dev/null)
  if jq -e '.. | objects | select(.id?=="ghidra" and .available?==true)' >/dev/null 2>&1 <<<"$out" \
     || tr -d ' \n' <<<"$out" | grep -qE '"id":"ghidra"[^{}]*"available":true'; then
    pass rea.ghidra "rea doctor: ghidra provider available"
  else warn rea.ghidra "rea doctor --json (60 s limit) does not report the ghidra provider as available (output ${#out} bytes; run 'rea doctor' by hand, check GHIDRA_INSTALL_DIR/JAVA_HOME in the wrapper)"; fi
}
sec_rauthy() {
  hdr "Rauthy identity provider (modules/apps/rauthy.nix, docs/authentik-replacement.md)"
  if ! systemctl cat podman-rauthy.service >/dev/null 2>&1; then skip rauthy.enabled "off by design: homelab.rauthy is not enabled (no podman-rauthy.service)"; return; fi
  local RA=http://127.0.0.1:18450 host=id.$DOMAIN code s st rc n a d cert disc iss
  s=$(systemctl is-active podman-rauthy 2>/dev/null); read -r st rc <<<"$(cstate rauthy)"
  if [[ $s == active && $st == running ]]; then (( ${rc:-0} > 5 )) && warn rauthy.ctr "running but restarted $rc times" || pass rauthy.ctr "running (restarts: ${rc:-0})"
  else fail rauthy.ctr "unit $s, container ${st:-missing} (journalctl -u podman-rauthy)"; fi
  code=$(hc "$B" "$RA/auth/v1/health"); [[ $code == 200 ]] && pass rauthy.health "/auth/v1/health 200" || fail rauthy.health "HTTP $code (database or raft not up?)"
  code=$(hc "$B" "$RA/auth/v1/ready"); [[ $code == 200 ]] && pass rauthy.ready "/auth/v1/ready 200" || warn rauthy.ready "HTTP $code"
  # discovery through the public name (Caddy, TLS, resolved locally): the issuer must be the public URL, because every
  # client compares it byte for byte (go-oidc: with the trailing slash).
  disc=$TMP/rauthy-disc
  code=$(HC_TIMEOUT=15 hc "$disc" "https://$host/auth/v1/.well-known/openid-configuration" "" --resolve "$host:443:127.0.0.1")
  iss=$(jq -r '.issuer // empty' "$disc" 2>/dev/null)
  if [[ $code == 200 && $iss == "https://$host/auth/v1/" ]]; then pass rauthy.discovery "issuer $iss"
  elif [[ $code == 200 ]]; then fail rauthy.discovery "issuer '$iss' is not https://$host/auth/v1/ (PUB_URL / PROXY_MODE)"
  else fail rauthy.discovery "HTTP $code from https://$host/auth/v1/.well-known/openid-configuration"; fi
  code=$(HC_TIMEOUT=15 hc "$B" "https://$host/auth/v1/oidc/certs" "" --resolve "$host:443:127.0.0.1")
  jq -e 'any(.keys[]?; .alg == "RS256")' "$B" >/dev/null 2>&1 && pass rauthy.jwks "signing keys published incl. RS256 (HTTP $code)" || fail rauthy.jwks "no RS256 key in the JWKS (HTTP $code); SFTPGo and Immich verify RS256"
  # certificate: valid for 14+ days, not a staging / local CA
  if have openssl; then
    cert=$(echo | openssl s_client -connect 127.0.0.1:443 -servername "$host" 2>/dev/null | openssl x509 -noout -issuer -checkend $((14*86400)) 2>/dev/null)
    if [[ -z $cert ]]; then fail rauthy.cert "no certificate served for $host (ACME failed? journalctl -u caddy, DNS for $host)"
    elif grep -q 'will expire' <<<"$cert"; then warn rauthy.cert "certificate for $host expires within 14 days"
    elif grep -qiE 'staging|fake|caddy local' <<<"$cert"; then warn rauthy.cert "non-production issuer for $host"
    else pass rauthy.cert "valid production certificate, more than 14 days left"; fi
  fi
  # the IdP must not sit behind forward auth, and its vhost must carry the rate limit
  code=$(curl -sS -o /dev/null -D "$TMP/h" -w '%{http_code}' --max-time 15 --resolve "$host:443:127.0.0.1" "https://$host/auth/v1/health" 2>/dev/null)
  [[ $code == 200 ]] && pass rauthy.open "$host answers without a forward-auth redirect" || fail rauthy.open "unauthenticated GET /auth/v1/health -> $code (the IdP must not be behind forward auth)"
  [[ -s $TMP/caddy.json ]] || curl -s -o "$TMP/caddy.json" --max-time 5 http://127.0.0.1:2019/config/ 2>/dev/null
  if [[ -s $TMP/caddy.json ]]; then
    n=$(jq --arg h "$host" '[.apps.http.servers[]?.routes[]? | select(any(.match[]?.host[]?; . == $h)) | .. | objects | select(.handler?=="rate_limit")] | length' "$TMP/caddy.json" 2>/dev/null)
    (( ${n:-0} > 0 )) && pass rauthy.ratelimit "rate_limit handler on the $host vhost" || fail rauthy.ratelimit "no rate_limit handler on the $host vhost"
  else warn rauthy.ratelimit "TODO: Caddy admin API config not read; cannot check the rate limit"; fi
  [[ -s /var/log/caddy/access-$host.log ]] && pass rauthy.log "CrowdSec access log for $host present" || warn rauthy.log "no non-empty /var/log/caddy/access-$host.log yet (no traffic?)"
  # data on its own dataset, replicated
  [[ $(findmnt -n -o SOURCE /srv/apps/rauthy 2>/dev/null) == rpool/apps/rauthy ]] && pass rauthy.dataset "/srv/apps/rauthy is the dataset rpool/apps/rauthy" || fail rauthy.dataset "/srv/apps/rauthy is not mounted from rpool/apps/rauthy (the data would sit on the root dataset)"
  a=$(snap_age rpool/apps/rauthy); [[ -z $a ]] && fail rauthy.snap "no snapshots of rpool/apps/rauthy (sanoid)" || { (( a > 7200 )) && warn rauthy.snap "newest snapshot $(human_age $a) old" || pass rauthy.snap "newest snapshot $(human_age $a) old"; }
  a=$(snap_age tank/replicas/rpool/apps/rauthy); [[ -z $a ]] && fail rauthy.replica "no replicated snapshot (syncoid)" || { (( a > 10800 )) && warn rauthy.replica "newest replicated snapshot $(human_age $a) old" || pass rauthy.replica "newest replicated snapshot $(human_age $a) old"; }
  # Rauthy's own nightly Hiqlite backup (02:30) inside the dataset
  d=$(find /srv/apps/rauthy/data/state_machine/backups -name 'backup_node_*' -mtime -2 2>/dev/null | wc -l)
  # a fresh instance has had no 02:30 run yet: no WARN while the dataset is younger than the 2-day window
  a=$(zfs get -H -p -o value creation rpool/apps/rauthy 2>/dev/null); a=$(( now - ${a:-0} ))
  if (( d > 0 )); then pass rauthy.backup "$d Hiqlite backup file(s) from the last 2 days"
  elif (( a < 172800 )); then pass rauthy.backup "no Hiqlite backup yet; rpool/apps/rauthy is only $(human_age $a) old (first nightly 02:30 run pending)"
  else warn rauthy.backup "no Hiqlite backup younger than 2 days in /srv/apps/rauthy/data/state_machine/backups (nightly 02:30; check journalctl -u podman-rauthy for hiqlite::backup)"; fi
  # mail: Rauthy logs a warning when the relay cannot be used
  n=$(journalctl -u podman-rauthy --since -24h --no-pager 2>/dev/null | grep -ciE 'smtp.*(error|fail|refused)|cannot send out any E-Mails')
  (( ${n:-0} == 0 )) && pass rauthy.smtp "no SMTP errors in the last 24 h" || warn rauthy.smtp "$n SMTP error line(s) in the last 24 h (journalctl -u podman-rauthy; relay credentials reused from Vaultwarden)"
}
# Mornye (download source and catalog search behind Octo, modules/apps/music/mornye.nix, docs/mornye.md): the owner
# installs its extensions by hand, so these checks only look at health, never at which extensions exist.
sec_fcc() {
  hdr "Free Claude Code proxy (modules/apps/free-claude-code.nix, docs/free-claude-code.md)"
  if ! systemctl cat free-claude-code.service >/dev/null 2>&1; then skip fcc.enabled "off by design: homelab.freeClaudeCode is not enabled"; return; fi
  local H=claude-proxy.$DOMAIN code s
  s=$(systemctl is-active free-claude-code); [[ $s == active ]] && pass fcc.unit active || fail fcc.unit "free-claude-code is $s (journalctl -u free-claude-code)"
  code=$(hc "$B" http://127.0.0.1:8083/health); [[ $code == 200 ]] && pass fcc.health "API answers on 127.0.0.1:8083" || fail fcc.health "HTTP $code from 127.0.0.1:8083/health"
  code=$(hc "$B" 'http://127.0.0.1:8083/v1/models?view=messages'); [[ $code == 401 ]] && pass fcc.api-auth "API refuses requests without the token" || fail fcc.api-auth "unauthenticated API request -> $code, expected 401"
  code=$(hc "$B" http://127.0.0.1:8083/admin); [[ $code == 404 ]] && pass fcc.api-noadmin "admin UI not reachable on the API listener" || fail fcc.api-noadmin "/admin on 8083 -> $code, expected 404"
  code=$(HC_TIMEOUT=15 hc "$B" "https://$H/admin/api/config" "" --resolve "$H:443:127.0.0.1"); [[ $code =~ ^(30[1237]|401)$ ]] && pass fcc.admin-auth "admin UI needs Authentik ($code)" || fail fcc.admin-auth "unauthenticated admin request -> $code (run scripts/authentik-claude-proxy.py if the provider is missing)"
  code=$(HC_TIMEOUT=15 hc "$B" "https://$H/admin/api/config/apply" 'request = "POST"' --resolve "$H:443:127.0.0.1" -H 'Origin: https://example.invalid'); [[ $code == 403 ]] && pass fcc.csrf "foreign Origin refused" || fail fcc.csrf "foreign Origin -> $code, expected 403"
  code=$(setpriv --reuid=nobody --regid=nogroup --clear-groups curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8082/admin 2>/dev/null); [[ $code == 000 ]] && pass fcc.guard "local users cannot reach the admin port" || fail fcc.guard "an unprivileged user reached 127.0.0.1:8082 ($code); nftables table fcc-admin-guard"
  s=$(ss -H -tln "sport = :8083" | awk '{print $4}' | grep -vE '^127\.0\.0\.1:|%tailscale0:'); [[ -z $s ]] && pass fcc.api-bind "8083 only on loopback and the tailnet interface" || fail fcc.api-bind "8083 is bound on another interface"
  if [[ -e /var/lib/fcc-client/enabled ]]; then pass fcc.routing "claude on this server uses the proxy"
  else skip fcc.routing "off by design: claude still uses Anthropic (no provider set up yet, or 'homelab-claude-proxy off')"; fi
}
sec_mornye() {
  hdr "Mornye (modules/apps/music/mornye.nix)"
  if ! systemctl cat podman-mornye.service >/dev/null 2>&1; then skip mornye.enabled "off by design: homelab.music.mornye is not enabled"; return; fi
  local s st rc ip n code url tok errs
  s=$(systemctl is-active podman-mornye 2>/dev/null); read -r st rc <<<"$(cstate mornye)"
  if [[ $s == active && $st == running ]]; then (( ${rc:-0} > 5 )) && warn mornye.ctr "running but restarted $rc times (journalctl -u podman-mornye)" || pass mornye.ctr "running (restarts: ${rc:-0})"
  else fail mornye.ctr "unit $s, container ${st:-missing} (journalctl -u podman-mornye)"; return; fi
  ip=$(podman inspect mornye --format '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' 2>/dev/null | awk '{print $1}')
  tok=$(sed -n 's/^MORNYE_WEB_TOKEN=//p' /var/lib/mornye-token/token.env 2>/dev/null)
  if [[ -z $ip || -z $tok ]]; then warn mornye.api "cannot reach the web API (container address '${ip:-none}', token file ${tok:+present}${tok:-missing})"; return; fi
  # the token goes through curl's config on stdin, not onto a command line
  mcurl() { printf 'url = "http://%s:8000%s%stoken=%s"\n' "$ip" "$1" "$2" "$tok" | curl -sS -K - -o "$TMP/mornye.out" -w '%{http_code}' --max-time "${3:-20}" 2>/dev/null; }
  code=$(mcurl /api/v1/extensions '?')
  if [[ $code == 200 ]]; then
    n=$(jq '[.providers[]?] | length' "$TMP/mornye.out" 2>/dev/null)
    (( ${n:-0} > 0 )) && pass mornye.ext "web API answers, ${n} extension providers loaded" || warn mornye.ext "web API answers but no extension provider is loaded (Octo's Mornye source can find nothing)"
  else fail mornye.ext "GET /api/v1/extensions -> HTTP ${code:-none} (web API down or token mismatch with Octo)"; fi
  # catalog search is what Octo asks Mornye for; it returned 500 while a required extension was missing
  code=$(mcurl '/api/v1/search?q=test&limit=1' '&' 30)
  if [[ $code == 200 ]] && jq -e '.tracks | type == "array"' "$TMP/mornye.out" >/dev/null 2>&1; then pass mornye.search "catalog search answers (HTTP 200)"
  else warn mornye.search "catalog search -> HTTP ${code:-none}; $(jq -r '.detail // empty' "$TMP/mornye.out" 2>/dev/null | head -c 120) (journalctl -u podman-mornye; an extension it needs may be missing)"; fi
  errs=$(journalctl -u podman-mornye --since -6h --no-pager -o cat 2>/dev/null | grep -cE 'Traceback|Internal Server Error| 500 ')
  (( ${errs:-0} > 20 )) && warn mornye.log "$errs error-looking lines in the last 6 h (journalctl -u podman-mornye)" || pass mornye.log "${errs:-0} error-looking lines in the last 6 h"
}

sec_parity() {
  hdr "Migration parity: SSO and config outside the databases (docs/migration-data-map.md)"
  local code u cfg v cs=cscli csc=()
  if ! have cscli; then
    cfg=$(systemctl cat crowdsec 2>/dev/null | grep -oE -- '-c [^ ]+' | head -1 | cut -d' ' -f2)
    cs=$(systemctl cat crowdsec 2>/dev/null | grep -oE '/nix/store/[^ ]*/bin/cscli' | head -1)
  fi
  csc=("$cs"); [[ -n ${cfg:-} ]] && csc=("$cs" -c "$cfg")
  local AKH="https://authentik.$DOMAIN/application/o/authorize/"

  # ---- Immich: oauth block of services.immich.settings (old immich.json via IMMICH_CONFIG_FILE)
  local IM=http://127.0.0.1:2283
  code=$(hc "$B" "$IM/api/server/features")
  [[ $code == 200 && $(jq -r .configFile "$B" 2>/dev/null) == true ]] && pass immich.config-file "server runs from a config file (IMMICH_CONFIG_FILE)" || fail immich.config-file "configFile is not true (HTTP $code): settings come from the database again, the oauth/integrity block is not applied"
  [[ $(jq -r .oauth "$B" 2>/dev/null) == true ]] && pass immich.sso "oauth enabled in /api/server/features" || fail immich.sso "oauth is NOT enabled: 'Sign in with Authentik' is missing (services.immich.settings.oauth, modules/apps/immich.nix)"
  [[ $(jq -r .passwordLogin "$B" 2>/dev/null) == true ]] && pass immich.password-login "password login still enabled (SSO is additional, as before)" || warn immich.password-login "password login disabled"
  code=$(hc "$B" "$IM/api/server/config"); v=$(jq -r .oauthButtonText "$B" 2>/dev/null)
  [[ -n $v && $v != null ]] && pass immich.sso-button "login button text: $v" || fail immich.sso-button "no oauth button text in /api/server/config"
  for ru in "https://immich.$DOMAIN/auth/login" "app.immich:///oauth-callback"; do
    code=$(hc "$B" "$IM/api/oauth/authorize" "header = \"content-type: application/json\"
data = \"{\\\"redirectUri\\\":\\\"$ru\\\"}\""); u=$(jq -r '.url // empty' "$B" 2>/dev/null)
    n=immich.sso-start.$([[ $ru == app.* ]] && echo mobile || echo web)
    if [[ $u == $AKH* ]]; then authz_flow "$n" "$u"; else fail "$n.url" "POST /api/oauth/authorize HTTP $code, no Authentik URL (issuerUrl/clientId wrong?)"; fi
  done

  # ---- Vaultwarden (oidcwarden): SSO_* env; start of the SSO login from the web vault
  local VW=http://127.0.0.1:8222
  code=$(hc "$B" "$VW/api/config"); [[ $(jq -r .settings.ssoEnabled "$B" 2>/dev/null) == true ]] && pass vw.sso-enabled "ssoEnabled in /api/config" || fail vw.sso-enabled "SSO is not enabled in Vaultwarden's config (SSO_ENABLED / SSO_* env, vaultwarden.nix)"
  code=$(hc "$B" "$VW/identity/connect/authorize?client_id=web&redirect_uri=https%3A%2F%2Fvaultwarden.$DOMAIN%2Fsso-connector.html&response_type=code&scope=api+offline_access&state=smoke&code_challenge=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&code_challenge_method=S256&response_mode=query&domain_hint=x" "" -D "$TMP/h")
  u=$(loc); if [[ $code =~ ^30[1278]$ && $u == $AKH* ]]; then authz_flow vw.sso-start "$u"; else fail vw.sso-start.url "SSO authorize HTTP $code, location '$(sed -E 's/\?.*//' <<<"$u")'"; fi

  # ---- qui: QUI__OIDC_* env (the login page lists the OIDC button from this endpoint)
  code=$(hc "$B" "http://127.0.0.1:7476/api/auth/oidc/config"); u=$(jq -r '.authorizationUrl // empty' "$B" 2>/dev/null)
  if [[ $code == 200 && $(jq -r .enabled "$B" 2>/dev/null) == true ]]; then pass qui.sso "OIDC enabled in qui"; else fail qui.sso "qui OIDC not enabled (HTTP $code; QUI__OIDC_* env, qui.nix)"; fi
  if [[ $u == $AKH* ]]; then authz_flow qui.sso-start "$u"; else fail qui.sso-start.url "no Authentik authorizationUrl from qui"; fi

  # ---- Navidrome: reverse-proxy auth (ReverseProxyUserHeader / Whitelist) behind Authentik forward auth
  local nu=""
  if getsec nu octo NAVIDROME_USER; then
    code=$(hc "$B" "http://127.0.0.1:4533/rest/ping.view?v=1.16.1&c=smoke&f=json" "header = \"X-authentik-username: $(cq "$nu")\"")
    [[ $(jq -r '."subsonic-response".status' "$B" 2>/dev/null) == ok ]] && pass navidrome.proxy-auth "identity header from loopback is accepted as login (ReverseProxyUserHeader)" || fail navidrome.proxy-auth "header X-authentik-username not accepted (HTTP $code): forward-auth users would land on Navidrome's own login"
    code=$(hc "$B" "http://127.0.0.1:4533/api/album?_end=1" ""); [[ $code == 401 ]] && pass navidrome.no-header "no header, no session -> 401" || fail navidrome.no-header "native API without credentials returned $code"
  else warn navidrome.proxy-auth "TODO: octo/NAVIDROME_USER not readable"; fi

  # ---- Notesnook: env that came from the old ConfigMap notesnook-env; Garage CORS lives in Garage's metadata
  for pair in "identity:DISABLE_SIGNUPS:true" "identity:INSTANCE_NAME:sandstorm" "sync:INSTANCE_NAME:sandstorm"; do
    IFS=: read -r cn var want_v <<<"$pair"
    v=$(podman exec "notesnook-$cn" printenv "$var" 2>/dev/null)
    [[ $v == "$want_v" ]] && pass "notesnook.$cn.$var" "$var=$v" || fail "notesnook.$cn.$var" "$var is '${v:-unset}', expected $want_v (notesnook.nix appEnv; DISABLE_SIGNUPS=false means public sign-ups)"
  done
  code=$(hc "$B" "http://127.0.0.1:3900/attachments/parity" "" -X OPTIONS -H 'Origin: https://app.notesnook.com' -H 'Access-Control-Request-Method: PUT' -D "$TMP/h")
  hdrs | grep -qi '^access-control-allow-origin:' && pass notesnook.cors "Garage answers CORS preflights for attachment uploads" || fail notesnook.cors "no CORS headers from Garage on the attachments bucket (web uploads fail; set with a PutBucketCors call, lives in Garage metadata)"

  # ---- Authentik: providers, outpost membership, redirect URIs (database state, asserted from outside)
  local out; out=$(timeout 120 podman exec -i authentik-server ak shell 2>/dev/null <<'PYEOF' | grep '^PARITY|'
from authentik.providers.oauth2.models import OAuth2Provider
from authentik.providers.proxy.models import ProxyProvider
from authentik.outposts.models import Outpost
emb = set(p.pk for o in Outpost.objects.filter(managed="goauthentik.io/outposts/embedded") for p in o.providers.all())
for p in ProxyProvider.objects.all():
    a = getattr(p, "application", None)
    print("PARITY|proxy|%s|%s|%s|%s" % (p.external_host, p.mode, a.slug if a else "-", p.pk in emb))
for p in OAuth2Provider.objects.all():
    a = getattr(p, "application", None)
    print("PARITY|oauth|%s|%s|%s" % (p.name, a.slug if a else "-", ",".join(r.url for r in p.redirect_uris)))
PYEOF
)
  if [[ -z $out ]]; then warn authentik.providers "could not read providers (ak shell in authentik-server failed)"
  else
    local h kind stale=""
    for h in $AUTH_HOSTS; do
      grep -q "^PARITY|proxy|https://$h.$DOMAIN|forward_single|[^|-][^|]*|True$" <<<"$out" && pass "authentik.proxy.$h" "forward-auth provider + application, in the embedded outpost" || fail "authentik.proxy.$h" "no forward-auth provider with application on the embedded outpost for https://$h.$DOMAIN"
    done
    for pair in "immich:immich" "vaultwarden:vaultwarden" "qui:qui-oidc"; do
      IFS=: read -r h slug <<<"$pair"
      grep -E "^PARITY\|oauth\|[^|]*\|$slug\|.*https://$h\.$DOMAIN/" <<<"$out" >/dev/null && pass "authentik.oauth.$h" "OIDC provider+application '$slug' with redirect URI on https://$h.$DOMAIN" || fail "authentik.oauth.$h" "no OIDC application '$slug' with a redirect URI on https://$h.$DOMAIN (old hostname?)"
    done
    # providers of apps that no longer exist here: removal candidates, never removed automatically
    while IFS='|' read -r _ kind a b c _; do
      if [[ $kind == proxy ]]; then h=${a#https://}; h=${h%%.*}; else h=$(sed -E 's#^https?://([^./]+)\..*#\1#' <<<"${c%%,*}"); fi
      [[ " $STATIC_HOSTS " == *" $h "* ]] || stale+="$h "
    done <<<"$out"
    [[ -z $stale ]] && pass authentik.stale "no providers for retired apps" || warn authentik.stale "providers for hostnames that are not served any more (removal candidates, owner decides): $(tr ' ' '\n' <<<"$stale" | sed '/^$/d' | sort -u | paste -sd' ')"
  fi
  v=$(podman exec authentik-server printenv AUTHENTIK_EMAIL__HOST 2>/dev/null); [[ -n $v ]] && pass authentik.email-env "SMTP host set for the server (password recovery / notifications)" || fail authentik.email-env "AUTHENTIK_EMAIL__HOST empty (authentik.nix)"

  # ---- SFTPGo: the old Nextcloud had Authentik SSO; files.nix has no OIDC block yet
  local sfc; sfc=$(systemctl show -p Environment sftpgo 2>/dev/null | grep -oE 'SFTPGO_CONFIG_FILE=[^ "]+' | cut -d= -f2)
  [[ -n $sfc ]] && grep -q 'config_url' "$sfc" 2>/dev/null && pass sftpgo.sso "OIDC configured in SFTPGo" || fail sftpgo.sso "no OIDC in SFTPGo's config (files.nix; the old Nextcloud logged in through Authentik)"
  code=$(hc "$B" "http://127.0.0.1:8090/web/client/oidclogin" "" -D "$TMP/h"); u=$(loc)
  if [[ $code =~ ^30[1278]$ && $u == $AKH* ]]; then authz_flow sftpgo.sso-start "$u"
  elif [[ $code =~ ^30[1278]$ && $u == "https://id.$DOMAIN/auth/v1/oidc/authorize"* ]]; then
    # Rauthy (docs/authentik-replacement.md): the authorize URL must lead to the login page, not to an error
    code=$(HC_TIMEOUT=15 hc "$B" "$u" "" --resolve "id.$DOMAIN:443:127.0.0.1" -D "$TMP/h")
    [[ $code =~ ^(200|30[1278])$ ]] && ! grep -qiE 'redirect.?uri|invalid.?client|unknown client' "$B" 2>/dev/null \
      && pass sftpgo.sso-start.flow "authorize -> Rauthy login (HTTP $code, no client or redirect-URI error)" \
      || fail sftpgo.sso-start.flow "Rauthy authorize returned HTTP $code (client 'files' or its redirect URI wrong?)"
  else fail sftpgo.sso-start.url "oidclogin HTTP $code, location '$(sed -E 's/\?.*//' <<<"$u")'"; fi

  # ---- CrowdSec: scenarios and whitelist that were custom on the old cluster
  v=$("${csc[@]}" scenarios list -o raw 2>/dev/null)
  grep -q 'custom/http-generic-bf-loose' <<<"$v" && pass crowdsec.loose-bf "loose http-generic-bf scenario loaded (old ConfigMap crowdsec-scenarios)" || fail crowdsec.loose-bf "custom/http-generic-bf-loose not loaded: the hub's strict generic brute-force limit applies again (security.nix)"
  "${csc[@]}" simulation status 2>&1 | grep -q 'crowdsecurity/http-generic-bf' && pass crowdsec.strict-simulated "hub http-generic-bf only simulates" || warn crowdsec.strict-simulated "hub http-generic-bf is not in simulation mode: two brute-force limits apply"
  v=$(grep -hoE '^ *ip: *\[[^]]+\]' /run/secrets/rendered/crowdsec-owner-whitelist.yaml 2>/dev/null | tr ',' '\n' | wc -l)
  (( ${v:-0} > 0 )) && [[ -e /etc/crowdsec/parsers/s02-enrich/owner-wan-whitelist.yaml ]] && pass crowdsec.owner-ips "$v owner WAN address(es) whitelisted from sops" || fail crowdsec.owner-ips "owner WAN whitelist parser missing or empty (crowdsec/OWNER_WAN_IPS in sops, security.nix)"
}

# ============================================================================ MAIN
printf 'awesomemediaserver smoke test  %s  host=%s\n' "$(date '+%F %T %Z')" "$(hostname)"
want sys    && sec_system
want net    && sec_network
want apps   && sec_apps
want vpn    && sec_vpn
want timers && sec_timers
want backup && sec_backup
want gaming && sec_gaming
want rea    && sec_rea
want rauthy && sec_rauthy
want fcc    && sec_fcc
want mornye && sec_mornye
want parity && sec_parity

printf '\n'; c 1; printf 'Summary: '; c 0
printf '%d PASS, %d FAIL, %d WARN, %d SKIP\n' "$NPASS" "$NFAIL" "$NWARN" "$NSKIP"

if (( SCHEDULED )); then REPORT=${REPORT:-/var/lib/homelab-smoke/last.md}; else REPORT=${REPORT:-/root/smoke-test-$(date +%F).md}; fi
mkdir -p "$(dirname "$REPORT")"
if [[ -n $RESULTS ]]; then   # machine-readable, one JSON object per line; line 1 says whether the run was complete
  {
    jq -nc --arg only "$ONLY" --argjson sched "$SCHEDULED" --argjson ts "$(date +%s)" '{meta:true, full:($only==""), scheduled:($sched==1), ts:$ts}'
    for i in "${!R_ST[@]}"; do
      jq -nc --arg n "${R_NAME[$i]}" --arg s "${R_ST[$i]}" --arg d "${R_DET[$i]}" --arg sec "${R_SEC[$i]}" '{name:$n, status:$s, detail:$d, section:$sec}'
    done
  } >"$RESULTS.tmp" && mv "$RESULTS.tmp" "$RESULTS"
fi
{
  echo "# Smoke test $(date '+%F %T %Z')"
  echo
  echo "Host: $(hostname), NixOS $(nixos-version 2>/dev/null), kernel $(uname -r), up $(awk '{d=int($1/86400);h=int($1%86400/3600);m=int($1%3600/60);printf "%dd %dh %dm",d,h,m}' /proc/uptime)"
  echo "Flags: vpn-killswitch=$DO_KILLSWITCH scheduled=$SCHEDULED only=${ONLY:-all}"
  echo
  echo "**Summary: $NPASS PASS, $NFAIL FAIL, $NWARN WARN, $NSKIP SKIP**"
  if (( NFAIL + NWARN > 0 )); then
    echo; echo "## Needs attention"; echo
    for i in "${!R_ST[@]}"; do [[ ${R_ST[$i]} == FAIL || ${R_ST[$i]} == WARN ]] && echo "- **${R_ST[$i]}** \`${R_NAME[$i]}\`: ${R_DET[$i]}"; done
  fi
  last=""
  for i in "${!R_ST[@]}"; do
    if [[ ${R_SEC[$i]} != "$last" ]]; then last=${R_SEC[$i]}; echo; echo "## $last"; echo; echo "| Result | Check | Detail |"; echo "|---|---|---|"; fi
    d=${R_DET[$i]//|/\\|}; echo "| ${R_ST[$i]} | \`${R_NAME[$i]}\` | $d |"
  done
} >"$REPORT"
chmod 600 "$REPORT"
echo "Report: $REPORT"
(( NFAIL == 0 ))
