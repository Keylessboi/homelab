#!/usr/bin/env bash
# Prowlarr setup, prune and speed test. Run ON the server, as root, AFTER the deploy that enabled
# modules/apps/music/prowlarr.nix (docs/prowlarr.md). Idempotent: run it again any time.
#
#   sudo scripts/prowlarr-setup.sh [--all-public-music] [--no-prune] [--dry-run]
#
# Steps (each prints counts only; indexer names go to stdout in the table, never into the repo):
#   a. remove indexers whose definition id is in   $LOCAL/deny.txt     (one id per line)
#   b. add indexers from                           $LOCAL/add.txt      (one Cardigann definition id per line),
#      optionally every public definition with music categories (--all-public-music), and the private
#      ones from                                   $LOCAL/private.json ([{definition, fields:{name:value}}])
#   c. FlareSolverr as tag-based indexer proxy (only if its unit runs)
#   d. qBittorrent download client (inside the namespace: loopback), credentials from /run/secrets
#   e. cellarr as a Lidarr application; the dead Readarr application is removed; no sync is triggered
#   f. speed test + prune: music search x3 per enabled indexer, DISABLE the slow/failing/empty ones
#      (never delete); an indexer that fails without FlareSolverr is retried with the tag
# Ends with:  HOMELAB_RESULT failed=N disabled=M kept=K
# Env: MAX_MS (default 6000), TEST_TERM (default "the"), RUN_TIMEOUT seconds per search (default 25),
#      PROWLARR_URL, LOCAL (default /var/lib/homelab-trials/prowlarr), NS_BRIDGE_ADDR (default 192.168.15.5),
#      CELLARR_URL, PROWLARR_URL_FOR_CELLARR.
# The API key is read from Prowlarr's config.xml and only passed to curl on stdin. No value is printed.
set -uo pipefail
export LC_ALL=C

ALL_PUBLIC=0; PRUNE=1; DRY=0
for a in "$@"; do
  case $a in
    --all-public-music) ALL_PUBLIC=1 ;;
    --no-prune) PRUNE=0 ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done
(( EUID == 0 )) || { echo "run as root (sudo $0)" >&2; exit 2; }

if [[ -z ${PROWLARR_SETUP_BOOTSTRAPPED:-} ]] && ! command -v jq >/dev/null 2>&1 && command -v nix >/dev/null 2>&1; then
  echo "jq missing, re-running under: nix shell nixpkgs#jq"
  PROWLARR_SETUP_BOOTSTRAPPED=1 exec nix shell nixpkgs#jq --command bash "$0" "$@"
fi
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 2; }
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 2; }

LOCAL=${LOCAL:-/var/lib/homelab-trials/prowlarr}
NS_ADDR=${SMOKE_NS_ADDR:-192.168.15.1}                 # vpnNamespaces.airvpn.namespaceAddress
BRIDGE_ADDR=${NS_BRIDGE_ADDR:-192.168.15.5}            # host side of the namespace veth (FlareSolverr)
URL=${PROWLARR_URL:-http://$NS_ADDR:9696}
CELLARR_URL=${CELLARR_URL:-http://10.89.0.20:8686}     # lib.nix cellarrAddr, as seen from the namespace
PROWLARR_URL_FOR_CELLARR=${PROWLARR_URL_FOR_CELLARR:-http://$NS_ADDR:9696}
MAX_MS=${MAX_MS:-6000}
TEST_TERM=${TEST_TERM:-the}
RUN_TIMEOUT=${RUN_TIMEOUT:-25}
TAG_LABEL=flaresolverr

umask 077
TMP=$(mktemp -d /run/prowlarr-setup.XXXXXX 2>/dev/null || mktemp -d); chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$LOCAL"; chmod 700 "$LOCAL"

FAILED=0; DISABLED=0; KEPT=0
say() { printf '%s\n' "$*"; }
bad() { say "FAIL: $*"; FAILED=$((FAILED + 1)); }

# ----------------------------------------------------------------------------- API key, helpers
KEY=$(sed -n 's:.*<ApiKey>\([^<]*\)</ApiKey>.*:\1:p' /var/lib/prowlarr/config.xml 2>/dev/null | head -1)
[[ -n $KEY ]] || { say "FAIL: no ApiKey in /var/lib/prowlarr/config.xml (is prowlarr.service running?)"; say "HOMELAB_RESULT failed=1 disabled=0 kept=0"; exit 1; }

# api METHOD PATH [BODYFILE] [curl args...]: body to $TMP/out, prints the HTTP code (000 on failure/timeout).
# The key and URL go through curl's stdin config, never argv.
api() {
  local m=$1 p=$2 body=${3:-} t=30; shift 3 2>/dev/null || shift $#
  local -a extra=()
  [[ -n $body ]] && extra+=(--data-binary "@$body" -H 'Content-Type: application/json')
  [[ -n ${API_TIMEOUT:-} ]] && t=$API_TIMEOUT
  printf 'url = "%s%s"\nheader = "X-Api-Key: %s"\n' "$URL" "$p" "$KEY" \
    | curl -sS -K - -X "$m" -o "$TMP/out" -w '%{http_code}' --max-time "$t" "${extra[@]}" "$@" 2>/dev/null || true
}
ok2() { [[ $1 == 200 || $1 == 201 || $1 == 202 ]]; }

for _ in 1 2 3 4 5 6; do
  c=$(api GET /api/v1/system/status); ok2 "$c" && break; sleep 5
done
ok2 "$c" || { say "FAIL: Prowlarr API at the namespace address answered HTTP $c"; say "HOMELAB_RESULT failed=1 disabled=0 kept=0"; exit 1; }
say "Prowlarr $(jq -r .version "$TMP/out") reachable"

# fileids FILE: definition ids from a one-per-line local file (comments and blanks ignored)
fileids() { [[ -r $1 ]] && sed -e 's/#.*//' -e 's/[[:space:]]//g' "$1" | grep -v '^$' || true; }
DENY=$(fileids "$LOCAL/deny.txt")
in_deny() { [[ -n $DENY ]] && grep -qxF -- "$1" <<<"$DENY"; }

refresh() { api GET /api/v1/indexer >/dev/null; cp "$TMP/out" "$TMP/indexers.json"; }
refresh

# ----------------------------------------------------------------------------- a. deny list
nrem=0
if [[ -n $DENY ]]; then
  while IFS=$'\t' read -r id def; do
    in_deny "$def" || continue
    if (( DRY )); then nrem=$((nrem + 1)); continue; fi
    c=$(api DELETE "/api/v1/indexer/$id"); if ok2 "$c" || [[ $c == 204 ]]; then nrem=$((nrem + 1)); else bad "could not remove indexer $id (HTTP $c)"; fi
  done < <(jq -r '.[]|[.id,.definitionName]|@tsv' "$TMP/indexers.json")
  refresh
fi
say "a. deny list: ${DENY:+$(wc -l <<<"$DENY")} entries, removed $nrem"

# ----------------------------------------------------------------------------- b. add indexers
c=$(api GET /api/v1/indexer/schema); ok2 "$c" || { bad "indexer schema HTTP $c"; }
cp "$TMP/out" "$TMP/schema.json"
have_def() { jq -e --arg d "$1" 'any(.[]; .definitionName==$d)' "$TMP/indexers.json" >/dev/null; }

# add_indexer DEFINITION [PRIVATE_FIELDS_JSON_FILE]  -> 0 added/updated, 1 failed, 2 unknown/skipped
add_indexer() {
  local def=$1 pf=${2:-} c
  if ! jq -e --arg d "$def" 'any(.[]; .definitionName==$d)' "$TMP/schema.json" >/dev/null; then return 2; fi
  if have_def "$def"; then
    [[ -z $pf ]] && return 2
    # private credentials given for an existing indexer: merge the fields and update it
    jq --arg d "$def" --slurpfile f "$pf" \
      '(.[]|select(.definitionName==$d)) | .fields |= map(. as $x | if ($f[0]|has($x.name)) then .value=$f[0][$x.name] else . end) | .enable=true' \
      "$TMP/indexers.json" >"$TMP/body.json"
    (( DRY )) && return 0
    local id; id=$(jq -r .id "$TMP/body.json")
    c=$(api PUT "/api/v1/indexer/$id?forceSave=true" "$TMP/body.json"); ok2 "$c" || return 1
    return 0
  fi
  jq --arg d "$def" --slurpfile f "${pf:-/dev/null}" \
    '(.[]|select(.definitionName==$d)) | .name=(.name // .definitionName) | .enable=true | .appProfileId=1 | .tags=[]
     | if ($f|length)>0 then .fields |= map(. as $x | if ($f[0]|has($x.name)) then .value=$f[0][$x.name] else . end) else . end' \
    "$TMP/schema.json" >"$TMP/body.json"
  (( DRY )) && return 0
  c=$(api POST "/api/v1/indexer?forceSave=true" "$TMP/body.json"); ok2 "$c" || return 1
  return 0
}

nadd=0; nfail=0; nskip=0
add_one() {  # add_one DEF [PF]
  local r; add_indexer "$@"; r=$?
  case $r in 0) nadd=$((nadd + 1)) ;; 1) nfail=$((nfail + 1)) ;; *) nskip=$((nskip + 1)) ;; esac
  refresh
}
while read -r def; do
  [[ -n $def ]] || continue
  in_deny "$def" && continue
  add_one "$def"
done < <(fileids "$LOCAL/add.txt")

npub=0
if (( ALL_PUBLIC )); then
  # public definitions with at least one music (3000-range) category, not present, not denied
  while read -r def; do
    [[ -n $def ]] || continue
    in_deny "$def" && continue
    have_def "$def" && continue
    add_one "$def"; npub=$((npub + 1))
  done < <(jq -r '.[]|select(.privacy=="public")|select(any(.capabilities.categories[]?; .id>=3000 and .id<4000))|.definitionName' "$TMP/schema.json")
fi

npriv=0; nprivfail=0
if [[ -r $LOCAL/private.json ]]; then
  while read -r idx; do
    def=$(jq -r ".[$idx].definition" "$LOCAL/private.json")
    jq ".[$idx].fields // {}" "$LOCAL/private.json" >"$TMP/pf.json"
    in_deny "$def" && continue
    add_indexer "$def" "$TMP/pf.json"; r=$?
    if [[ $r == 0 ]]; then npriv=$((npriv + 1)); else nprivfail=$((nprivfail + 1)); fi
    refresh
  done < <(jq -r 'keys[]' "$LOCAL/private.json" 2>/dev/null)
  rm -f "$TMP/pf.json"
  (( nprivfail )) && bad "$nprivfail private indexer(s) could not be added/updated (unknown definition or rejected fields)"
fi
(( nfail )) && bad "$nfail indexer(s) could not be added (required settings without defaults?)"
say "b. added $nadd (public-music extras scanned: $npub), skipped $nskip (unknown or present), failed $nfail; private.json applied $npriv, failed $nprivfail"

# ----------------------------------------------------------------------------- c. FlareSolverr proxy
TAG_ID=""
if systemctl is-active --quiet flaresolverr.service; then
  c=$(api GET /api/v1/tag); ok2 "$c" && TAG_ID=$(jq -r --arg l "$TAG_LABEL" '.[]|select(.label==$l)|.id' "$TMP/out" | head -1)
  if [[ -z $TAG_ID ]] && (( ! DRY )); then
    printf '{"label":"%s"}' "$TAG_LABEL" >"$TMP/tag.json"
    c=$(api POST /api/v1/tag "$TMP/tag.json"); ok2 "$c" && TAG_ID=$(jq -r .id "$TMP/out")
  fi
  c=$(api GET /api/v1/indexerProxy); np=$(jq '[.[]|select(.implementation=="FlareSolverr")]|length' "$TMP/out" 2>/dev/null || echo 0)
  if [[ -n $TAG_ID && ${np:-0} == 0 ]] && (( ! DRY )); then
    c=$(api GET /api/v1/indexerProxy/schema)
    jq --argjson t "$TAG_ID" --arg h "http://$BRIDGE_ADDR:8191/" \
      '[.[]|select(.implementation=="FlareSolverr")][0] | .name="FlareSolverr" | .tags=[$t]
       | .fields |= map(if .name=="host" then .value=$h else . end)' "$TMP/out" >"$TMP/body.json"
    c=$(api POST "/api/v1/indexerProxy?forceSave=true" "$TMP/body.json")
    if ok2 "$c"; then np=1; else bad "FlareSolverr proxy not created (HTTP $c)"; fi
  fi
  say "c. FlareSolverr proxy present: ${np:-0}, tag id ${TAG_ID:-none} (applied only to indexers that fail without it)"
else
  say "c. flaresolverr.service not active: proxy step skipped"
fi

# ----------------------------------------------------------------------------- d. qBittorrent
QB_USER=$(sed -n 's/^QBIT_USER=//p' /run/secrets/rendered/reapers.env 2>/dev/null | head -1)
QB_PASS=""; [[ -r /run/secrets/qbittorrent-webui/QBITTORRENT_PASSWORD ]] && QB_PASS=$(<"/run/secrets/qbittorrent-webui/QBITTORRENT_PASSWORD")
if [[ -z $QB_USER || -z $QB_PASS ]]; then
  say "d. qBittorrent: SKIPPED (credentials not readable under /run/secrets)"
else
  c=$(api GET /api/v1/downloadclient); nq=$(jq '[.[]|select(.implementation=="QBittorrent")]|length' "$TMP/out" 2>/dev/null || echo 0)
  if [[ ${nq:-0} == 0 ]]; then
    c=$(api GET /api/v1/downloadclient/schema)
    jq --arg u "$QB_USER" --arg p "$QB_PASS" \
      '[.[]|select(.implementation=="QBittorrent")][0] | .name="qBittorrent" | .enable=true
       | .fields |= map(if .name=="host" then .value="127.0.0.1" elif .name=="port" then .value=8080
                        elif .name=="useSsl" then .value=false elif .name=="username" then .value=$u
                        elif .name=="password" then .value=$p elif .name=="category" then .value="prowlarr" else . end)' \
      "$TMP/out" >"$TMP/body.json"
    if (( DRY )); then say "d. qBittorrent: would add"; else
      c=$(api POST /api/v1/downloadclient "$TMP/body.json")
      if ok2 "$c"; then say "d. qBittorrent: added (host loopback inside the namespace, port 8080, category prowlarr)"
      else
        c=$(api POST "/api/v1/downloadclient?forceSave=true" "$TMP/body.json"); if ok2 "$c"; then say "d. qBittorrent: added without a passing test (qBittorrent not answering?)"; else bad "qBittorrent client not created (HTTP $c)"; fi
      fi
    fi
  else say "d. qBittorrent: already configured ($nq)"; fi
  QB_PASS=""
fi
rm -f "$TMP/body.json"

# ----------------------------------------------------------------------------- e. cellarr application
CK=""; [[ -r /run/secrets/lidarr-api/LIDARR_API_KEY ]] && CK=$(<"/run/secrets/lidarr-api/LIDARR_API_KEY")
c=$(api GET /api/v1/applications)
if ok2 "$c"; then
  while read -r id; do
    [[ -n $id ]] || continue
    (( DRY )) || api DELETE "/api/v1/applications/$id" >/dev/null
    say "e. removed dead Readarr application id $id"
  done < <(jq -r '.[]|select(.implementation=="Readarr")|.id' "$TMP/out")
  api GET /api/v1/applications >/dev/null
  nl=$(jq '[.[]|select(.implementation=="Lidarr")]|length' "$TMP/out" 2>/dev/null || echo 0)
  if [[ -z $CK ]]; then say "e. cellarr application: SKIPPED (lidarr-api key not readable under /run/secrets)"
  elif [[ ${nl:-0} -gt 0 ]]; then say "e. cellarr application: already configured ($nl)"
  elif (( DRY )); then say "e. cellarr application: would add"
  else
    c=$(api GET /api/v1/applications/schema)
    jq --arg k "$CK" --arg b "$CELLARR_URL" --arg p "$PROWLARR_URL_FOR_CELLARR" \
      '[.[]|select(.implementation=="Lidarr")][0] | .name="cellarr" | .syncLevel="fullSync"
       | .fields |= map(if .name=="prowlarrUrl" then .value=$p elif .name=="baseUrl" then .value=$b elif .name=="apiKey" then .value=$k else . end)' \
      "$TMP/out" >"$TMP/body.json"
    # cellarr is a library writer that is deliberately not running during the music migration:
    # save without the connection test when its unit is down; never start it from here.
    if systemctl is-active --quiet podman-cellarr.service; then q=""; else q="?forceSave=true"; fi
    c=$(api POST "/api/v1/applications$q" "$TMP/body.json")
    if ok2 "$c"; then say "e. cellarr application: added ($([[ -z $q ]] && echo "tested, cellarr running" || echo "saved untested, cellarr not running"))"; else bad "cellarr application not created (HTTP $c)"; fi
    rm -f "$TMP/body.json"
  fi
else bad "applications list HTTP $c"; fi
CK=""

# ----------------------------------------------------------------------------- f. speed test + prune
if (( ! PRUNE )); then
  say "f. prune skipped (--no-prune)"
else
  refresh
  DAY=$(date +%F); TSV="$LOCAL/speedtest-$DAY.tsv"
  printf 'id\tname\tprotocol\tprivacy\tmedian_ms\tresults\truns_failed\ttag\taction\n' >"$TSV"; chmod 600 "$TSV"
  printf '%-4s %-28s %-8s %-8s %9s %7s  %s\n' id name protocol privacy median_ms results action

  # run_search ID -> sets MED (ms), RES (max result count), ERRS (failed runs of 3)
  run_search() {
    local id=$1 code t ms; local -a times=(); RES=0; ERRS=0
    for _ in 1 2 3; do
      t=$(printf 'url = "%s/api/v1/search?query=%s&indexerIds=%s&categories=3000&type=search"\nheader = "X-Api-Key: %s"\n' "$URL" "$TEST_TERM" "$id" "$KEY" \
        | curl -sS -K - -o "$TMP/s.json" -w '%{http_code} %{time_total}' --max-time "$RUN_TIMEOUT" 2>/dev/null || echo "000 $RUN_TIMEOUT")
      code=${t%% *}; ms=$(awk -v s="${t##* }" 'BEGIN{printf "%d", s*1000}')
      if [[ $code == 200 ]] && jq -e 'type=="array"' "$TMP/s.json" >/dev/null 2>&1; then
        local n; n=$(jq 'length' "$TMP/s.json"); (( n > RES )) && RES=$n
      else ERRS=$((ERRS + 1)); fi
      times+=("$ms")
    done
    MED=$(printf '%s\n' "${times[@]}" | sort -n | sed -n 2p)
  }
  bad_result() { (( ERRS >= 2 )) || (( RES == 0 )); }

  while IFS=$'\t' read -r id name proto priv; do
    run_search "$id"; tagged=no
    # failing without FlareSolverr: retry once with the tag, keep it only if that is clearly better
    if [[ -n $TAG_ID ]] && bad_result && (( ! DRY )); then
      o_res=$RES; o_err=$ERRS; o_med=$MED
      jq --argjson i "$id" --argjson t "$TAG_ID" '.[]|select(.id==$i)|.tags=((.tags+[$t])|unique)' "$TMP/indexers.json" >"$TMP/body.json"
      c=$(api PUT "/api/v1/indexer/$id?forceSave=true" "$TMP/body.json")
      if ok2 "$c"; then
        run_search "$id"
        if bad_result || (( RES <= o_res && ERRS >= o_err )); then
          jq --argjson i "$id" --argjson t "$TAG_ID" '.[]|select(.id==$i)|.tags=(.tags-[$t])' "$TMP/indexers.json" >"$TMP/body.json"
          api PUT "/api/v1/indexer/$id?forceSave=true" "$TMP/body.json" >/dev/null
          RES=$o_res; ERRS=$o_err; MED=$o_med
        else tagged=yes; fi
      fi
      rm -f "$TMP/body.json"
    fi
    action=keep
    if (( ERRS >= 2 )); then action="disable:errors"
    elif (( RES == 0 )); then action="disable:no-results"
    elif (( MED > MAX_MS )); then action="disable:slow"; fi
    if [[ $action == disable:* ]]; then
      if (( DRY )); then :; else
        jq --argjson i "$id" '.[]|select(.id==$i)|.enable=false' "$TMP/indexers.json" >"$TMP/body.json"
        c=$(api PUT "/api/v1/indexer/$id?forceSave=true" "$TMP/body.json")
        ok2 "$c" || bad "could not disable indexer $id (HTTP $c)"
        rm -f "$TMP/body.json"
      fi
      DISABLED=$((DISABLED + 1))
    else KEPT=$((KEPT + 1)); fi
    printf '%-4s %-28s %-8s %-8s %9s %7s  %s\n' "$id" "${name:0:28}" "$proto" "$priv" "$MED" "$RES" "$action$([[ $tagged == yes ]] && echo '+flaresolverr')"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$name" "$proto" "$priv" "$MED" "$RES" "$ERRS" "$tagged" "$action" >>"$TSV"
  done < <(jq -r '.[]|select(.enable==true)|[.id,.name,.protocol,.privacy]|@tsv' "$TMP/indexers.json")
  say "f. table saved to $TSV (mode 0600, outside the repo); MAX_MS=$MAX_MS, term-based music search x3"
fi

say "HOMELAB_RESULT failed=$FAILED disabled=$DISABLED kept=$KEPT"
(( FAILED == 0 ))
