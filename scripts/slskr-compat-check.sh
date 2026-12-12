#!/usr/bin/env bash
# Compare the slskd API (reference) with the slskr trial (docs/slskr.md): status codes and JSON key
# shapes (jq paths, never values) for the READ-ONLY endpoints our clients use.
#
# Usage: SLSKD_URL=http://192.168.15.1:5030 SLSKD_KEY=... SLSKR_URL=http://192.168.15.1:5031 SLSKR_KEY=... \
#        scripts/slskr-compat-check.sh
# Optional: SLSKD_WEB_USER/SLSKD_WEB_PASS + SLSKR_WEB_USER/SLSKR_WEB_PASS also compare the password
# login (POST /api/v0/session, what Octo uses; it only mints a token). Keys are sent as X-API-Key
# (what Tubifarry's Slskd client uses) and never printed. Only GET (plus that login POST) is sent.
#
# Endpoints (slskd v0 API; from the Tubifarry "Slskd" download client in the cellarr sidecar, Octo's
# Soulseek client, scripts/smoke-test.sh and the 2026-12-11 hand-over report, Task 4):
#   /health                       smoke test (no auth)
#   /api/v0/session/enabled       does the server require auth (no auth)
#   /api/v0/application           version/state (Tubifarry connection test)
#   /api/v0/server                Soulseek connection state (smoke test, Octo)
#   /api/v0/options               effective options (Tubifarry reads the download dir)
#   /api/v0/searches              search list (Tubifarry polls searches it created)
#   /api/v0/transfers/downloads   download queue (Tubifarry/Octo poll progress)
#   /api/v0/transfers/uploads     upload queue
#   /api/v0/shares                share list
#   POST /api/v0/session          password login (Octo), only with the *_WEB_* variables
# Not compared here because they change state: POST /searches, POST /transfers/downloads/{user},
# DELETE /transfers/downloads/{user}/{id}. Test those by hand with a throwaway search.
#
# Exit 0 always except usage errors; the result is the last line: HOMELAB_RESULT failed=N
set -u
: "${SLSKD_URL:?}" "${SLSKD_KEY:?}" "${SLSKR_URL:?}" "${SLSKR_KEY:?}"
for t in jq curl; do command -v "$t" >/dev/null || { echo "needs $t" >&2; exit 2; }; done
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
failed=0

# jq filter: sorted unique key paths with array indexes collapsed.
shape='[paths | map(if type == "number" then "[]" else . end) | join(".")] | unique | .[]'

# get <tag> <base> <key> <path> -> prints status code, writes $tmp/<tag>.json
get() {
  local tag=$1 base=$2 key=$3 path=$4
  curl -sS -m 20 -o "$tmp/$tag.body" -w '%{http_code}' -X GET -H "X-API-Key: $key" "$base$path" 2>/dev/null || true
}
login() { # <tag> <base> <user> <pass> -> status
  curl -sS -m 20 -o "$tmp/$1.body" -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    --data "$(jq -cn --arg u "$3" --arg p "$4" '{username:$u,password:$p}')" "$2/api/v0/session" 2>/dev/null || true
}

printf '%-32s %-6s %-6s %s\n' ENDPOINT SLSKD SLSKR SHAPE
compare() { # <label> <code_d> <code_r>
  local label=$1 cd=$2 cr=$3 res
  [[ $cd == 000 || $cr == 000 ]] && { printf "%-32s %-6s %-6s %s\n" "$label" "$cd" "$cr" "UNREACHABLE"; failed=$((failed + 1)); return; }
  jq -r "$shape" "$tmp/d.body" 2>/dev/null | sort >"$tmp/d.shape"
  jq -r "$shape" "$tmp/r.body" 2>/dev/null | sort >"$tmp/r.shape"
  if [[ $cd != "$cr" ]]; then res="STATUS-DIFF"; failed=$((failed + 1))
  elif [[ ! -s $tmp/d.shape && ! -s $tmp/r.shape ]]; then res="same (no JSON body)"
  elif diff -q "$tmp/d.shape" "$tmp/r.shape" >/dev/null; then res="same ($(wc -l <"$tmp/d.shape") paths)"
  else
    res="DIFF (-$(comm -23 "$tmp/d.shape" "$tmp/r.shape" | wc -l) missing in slskr, +$(comm -13 "$tmp/d.shape" "$tmp/r.shape" | wc -l) extra)"
    failed=$((failed + 1))
    { comm -23 "$tmp/d.shape" "$tmp/r.shape" | sed 's/^/    missing in slskr: /'
      comm -13 "$tmp/d.shape" "$tmp/r.shape" | sed 's/^/    only in slskr:    /'; } >>"$tmp/details"
  fi
  printf '%-32s %-6s %-6s %s\n' "$label" "$cd" "$cr" "$res"
}

: >"$tmp/details"
for p in /health /api/v0/session/enabled /api/v0/application /api/v0/server /api/v0/options \
         /api/v0/searches /api/v0/transfers/downloads /api/v0/transfers/uploads /api/v0/shares; do
  cd=$(get d "$SLSKD_URL" "$SLSKD_KEY" "$p");
  cr=$(get r "$SLSKR_URL" "$SLSKR_KEY" "$p")
  compare "$p" "$cd" "$cr"
done
if [[ -n ${SLSKD_WEB_USER:-} && -n ${SLSKR_WEB_USER:-} ]]; then
  cd=$(login d "$SLSKD_URL" "$SLSKD_WEB_USER" "${SLSKD_WEB_PASS:-}")
  cr=$(login r "$SLSKR_URL" "$SLSKR_WEB_USER" "${SLSKR_WEB_PASS:-}")
  compare "POST /api/v0/session" "$cd" "$cr"
fi
if [[ -s $tmp/details ]]; then echo; echo "Path differences (keys only, [] = array element):"; cat "$tmp/details"; fi
echo "HOMELAB_RESULT failed=$failed"
