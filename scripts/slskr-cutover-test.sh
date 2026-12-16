#!/usr/bin/env bash
# slskr cutover test (docs/slskr.md "Cutover and rollback"): run by a person (or the agent) in the maintenance
# window AFTER slskr took port 6874 and slskd was stopped. Not part of the smoke test, never run by a timer.
#
# What it does: read-only API checks, ONE search ("kevin macleod", freely licensed music) and ONE small
# download of a Kevin MacLeod file into the scratch dir (/srv/scratch/slskr-trial/complete in the test setup).
# It prints PASS/FAIL per check and ends with the line `HOMELAB_RESULT failed=N` (N = failed checks).
# It never prints a key or a password and needs root only to read the trial API key file.
#
# Env (all optional):
#   SLSKR_URL   default http://192.168.15.1:5041 (test); after the cutover commit use http://192.168.15.1:5030
#   SLSKR_KEY_FILE  file with the API key; default /var/lib/homelab-trials/slskr/api_key (test),
#                   /run/secrets/slskd/SLSKD_API_KEY after the cutover commit
#   MIN_RESPONSES default 20 (slskd got 250 for the same search earlier), SEARCH_WAIT 30 (seconds),
#   DL_WAIT 240 (seconds for the download), MAX_BYTES 8000000 (largest file we are willing to fetch)
#
# What Octo and cellarr (Tubifarry) read from the slskd API, and are therefore checked here:
#   GET /api/v0/application (version), /server (isConnected, isLoggedIn, state), /options (directories.downloads),
#   POST /api/v0/searches {id, searchText}, GET /searches/{id} (state, isComplete, responseCount, fileCount),
#   GET /searches/{id}/responses (username, files[].filename/size, hasFreeUploadSlot), POST
#   /transfers/downloads/{user} [{filename,size}], GET /transfers/downloads (username, directories[].files[].id,
#   state, percentComplete), /transfers/uploads, DELETE /searches/{id}. Octo logs in with POST /api/v0/session
#   (checked only when SLSKR_WEB_USER and SLSKR_WEB_PASS are exported; never needed for the API key checks).
set -u
URL=${SLSKR_URL:-http://192.168.15.1:5041}
KEYF=${SLSKR_KEY_FILE:-/var/lib/homelab-trials/slskr/api_key}
MINR=${MIN_RESPONSES:-20}; SWAIT=${SEARCH_WAIT:-30}; DWAIT=${DL_WAIT:-240}; MAXB=${MAX_BYTES:-8000000}
for t in jq curl; do command -v "$t" >/dev/null || { echo "needs $t" >&2; exit 2; }; done
[[ -r $KEYF ]] || { echo "cannot read $KEYF (run as root)" >&2; exit 2; }
tmp=$(mktemp -d); chmod 700 "$tmp"; trap 'rm -rf "$tmp"' EXIT
{ printf 'X-API-Key: '; tr -d '\r\n' <"$KEYF"; printf '\n'; } >"$tmp/hdr"; chmod 600 "$tmp/hdr"
failed=0; sid=""
pass() { printf 'PASS %-22s %s\n' "$1" "$2"; }
fail() { printf 'FAIL %-22s %s\n' "$1" "$2"; failed=$((failed + 1)); }
api() { # <method> <path> [json body] -> prints HTTP code, body in $tmp/out
  local m=$1 p=$2 d=${3:-}
  if [[ -n $d ]]; then curl -sS -m 30 -o "$tmp/out" -w '%{http_code}' -X "$m" -H "@$tmp/hdr" -H 'Content-Type: application/json' --data "$d" "$URL$p" 2>/dev/null || echo 000
  else curl -sS -m 30 -o "$tmp/out" -w '%{http_code}' -X "$m" -H "@$tmp/hdr" "$URL$p" 2>/dev/null || echo 000; fi
}
cleanup() { [[ -n $sid ]] && api DELETE "/api/v0/searches/$sid" >/dev/null; }
trap 'cleanup; rm -rf "$tmp"' EXIT

echo "slskr cutover test against $URL ($(date -u +%FT%TZ))"

# 1. reachable, auth, application
c=$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "$URL/health" 2>/dev/null || echo 000)
[[ $c == 200 ]] && pass health "/health 200" || fail health "/health HTTP $c (is slskr up on this port?)"
c=$(api GET /api/v0/application)
if [[ $c == 200 ]]; then pass application "API key accepted, version $(jq -r '.version // .Version // "?"' "$tmp/out")"
else fail application "HTTP $c (API key / CIDR?)"; fi

# 2. Soulseek state
c=$(api GET /api/v0/server)
if [[ $c == 200 ]]; then
  cn=$(jq -r '.isConnected' "$tmp/out"); lg=$(jq -r '.isLoggedIn' "$tmp/out"); st=$(jq -r '.state' "$tmp/out")
  [[ $cn == true && $lg == true ]] && pass soulseek "connected and logged in ($st)" || fail soulseek "state $st (isConnected=$cn isLoggedIn=$lg)"
else fail soulseek "GET /server HTTP $c"; fi

# 3. options (Tubifarry reads the download directory)
c=$(api GET /api/v0/options); dl=""
if [[ $c == 200 ]]; then
  dl=$(jq -r '.directories.downloads // empty' "$tmp/out")
  [[ -n $dl ]] && pass options "directories.downloads present ($dl)" || fail options "no .directories.downloads in /options (Tubifarry needs it)"
else fail options "HTTP $c"; fi

# 4. uploads and queue endpoints answer, with the slskd shape (array of {username, directories[]})
for p in /api/v0/transfers/uploads /api/v0/transfers/downloads; do
  c=$(api GET "$p")
  if [[ $c == 200 ]] && jq -e 'type == "array"' "$tmp/out" >/dev/null 2>&1; then pass "ep.${p##*/}" "$p 200, JSON array ($(jq 'length' "$tmp/out") users)"
  else fail "ep.${p##*/}" "$p HTTP $c or not a JSON array"; fi
done
c=$(api GET /api/v0/shares); [[ $c == 200 ]] && pass ep.shares "/shares 200" || fail ep.shares "/shares HTTP $c"

# 5. Octo password login, only when credentials are exported
if [[ -n ${SLSKR_WEB_USER:-} && -n ${SLSKR_WEB_PASS:-} ]]; then
  c=$(curl -sS -m 20 -o "$tmp/out" -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
      --data "$(jq -cn --arg u "$SLSKR_WEB_USER" --arg p "$SLSKR_WEB_PASS" '{username:$u,password:$p}')" "$URL/api/v0/session" 2>/dev/null || echo 000)
  [[ $c == 200 && $(jq -r '.token // empty' "$tmp/out") != "" ]] && pass octo.login "POST /session returns a token (Octo flow)" || fail octo.login "POST /session HTTP $c or no token"
else echo "SKIP octo.login           export SLSKR_WEB_USER and SLSKR_WEB_PASS to test Octo's password login"; fi

# 6. search: >= MINR responses within SWAIT seconds (slskd got 250)
sid=$(cat /proc/sys/kernel/random/uuid)
c=$(api POST /api/v0/searches "$(jq -cn --arg id "$sid" '{id:$id, searchText:"kevin macleod"}')")
if [[ $c == 200 || $c == 201 ]]; then
  n=0; t0=$SECONDS; done_=false
  while (( SECONDS - t0 < SWAIT )); do
    sleep 3; c=$(api GET "/api/v0/searches/$sid")
    [[ $c == 200 ]] || continue
    n=$(jq -r '.responseCount // 0' "$tmp/out"); done_=$(jq -r '.isComplete // false' "$tmp/out")
    [[ $done_ == true ]] && break
  done
  fc=$(jq -r '.fileCount // 0' "$tmp/out")
  (( n >= MINR )) && pass search "$n responses ($fc files) in $((SECONDS - t0)) s, wanted >= $MINR" || fail search "only $n responses in $((SECONDS - t0)) s, wanted >= $MINR (peer port 6874 reachable? check journalctl -u slskr)"
  jq -e 'has("state") and has("responseCount") and has("isComplete")' "$tmp/out" >/dev/null 2>&1 && pass search.shape "state/responseCount/isComplete present" || fail search.shape "search object lacks state/responseCount/isComplete (Tubifarry polls them)"
else fail search "POST /searches HTTP $c"; sid=""; fi

# 7. one small download of a Kevin MacLeod file
user=""; file=""; size=0
if [[ -n $sid ]]; then
  c=$(api GET "/api/v0/searches/$sid/responses")
  if [[ $c == 200 ]]; then
    jq -e 'type == "array" and (length == 0 or (.[0] | has("username") and has("files")))' "$tmp/out" >/dev/null 2>&1 \
      && pass search.responses "responses carry username/files" || fail search.responses "unexpected /responses shape"
    sel=$(jq -c --argjson max "$MAXB" '[ .[] | select(.hasFreeUploadSlot == true) | .username as $u | .files[]?
        | select((.filename | ascii_downcase | test("macleod")) and (.filename | ascii_downcase | test("\\.(mp3|ogg|opus)$")) and .size > 300000 and .size < $max)
        | {u:$u, f:.filename, s:.size} ] | sort_by(.s) | .[0] // empty' "$tmp/out")
    if [[ -n $sel ]]; then user=$(jq -r .u <<<"$sel"); file=$(jq -r .f <<<"$sel"); size=$(jq -r .s <<<"$sel"); fi
  else fail search.responses "GET responses HTTP $c"; fi
fi
if [[ -n $user ]]; then
  c=$(api POST "/api/v0/transfers/downloads/$(jq -rn --arg u "$user" '$u|@uri')" "$(jq -cn --arg f "$file" --argjson s "$size" '[{filename:$f,size:$s}]')")
  if [[ $c == 200 || $c == 201 || $c == 204 ]]; then
    t0=$SECONDS; state=""
    while (( SECONDS - t0 < DWAIT )); do
      sleep 5; c=$(api GET /api/v0/transfers/downloads)
      [[ $c == 200 ]] || continue
      state=$(jq -r --arg u "$user" --arg f "$file" '[.[] | select(.username == $u) | .directories[]?.files[]? | select(.filename == $f)] | .[0].state // empty' "$tmp/out")
      [[ $state == Completed* ]] && break
    done
    [[ $state == "Completed, Succeeded" ]] && pass download "one file ($size bytes) finished in $((SECONDS - t0)) s" || fail download "state '${state:-none}' after $((SECONDS - t0)) s (queued remotely? try again; a peer may be slow, not necessarily slskr)"
    if [[ $state == "Completed, Succeeded" && -n $dl && -d $dl ]]; then
      leaf=${file##*[\\/]}
      find "$dl" -type f -name "$leaf" -size +100k 2>/dev/null | grep -q . && pass download.file "file present under $dl" || fail download.file "transfer says done but no file named like the download under $dl"
    fi
    id=$(jq -r --arg u "$user" --arg f "$file" '[.[] | select(.username == $u) | .directories[]?.files[]? | select(.filename == $f)] | .[0].id // empty' "$tmp/out")
    [[ -n $id ]] && api DELETE "/api/v0/transfers/downloads/$(jq -rn --arg u "$user" '$u|@uri')/$id?remove=true" >/dev/null
  else fail download "POST /transfers/downloads HTTP $c"; fi
elif [[ -n $sid ]]; then fail download "no suitable small Kevin MacLeod file with a free upload slot in the responses"; fi

echo "HOMELAB_RESULT failed=$failed"
exit $(( failed > 0 ))
