#!/usr/bin/env bash
# Stop cellarr from treating an Opus file as "below cutoff" (which would search for a FLAC upgrade and
# loop): turn upgrades off in every quality profile. Missing tracks are still searched with the same
# preference, so sources keep delivering FLAC; the converter then turns those into Opus.
#   sudo scripts/cellarr-no-upgrades.sh            show the profiles and what would change
#   sudo scripts/cellarr-no-upgrades.sh --apply    save the before-state, then PUT upgradeAllowed=false
#   sudo scripts/cellarr-no-upgrades.sh --restore  PUT the saved before-state back
# Needs cellarr running (http://127.0.0.1:8686). Before-state: /var/lib/music-opus/cellarr-profiles-before.json
set -euo pipefail
(( EUID == 0 )) || { echo "run as root" >&2; exit 2; }
if ! command -v jq >/dev/null 2>&1; then exec nix shell nixpkgs#jq --command bash "$0" "$@"; fi
URL=http://127.0.0.1:8686/api/v1
KEY=$(cat /run/secrets/lidarr-api/LIDARR_API_KEY)
BEFORE=/var/lib/music-opus/cellarr-profiles-before.json
api() { printf 'header = "X-Api-Key: %s"\n' "$KEY" | curl -fsS -K - -H 'Content-Type: application/json' "$@"; }
mkdir -p /var/lib/music-opus
case "${1:-}" in
  --restore)
    jq -c '.[]' "$BEFORE" | while read -r p; do
      id=$(jq -r .id <<<"$p"); api -X PUT "$URL/qualityprofile/$id" -d "$p" >/dev/null && echo "restored profile $id"
    done ;;
  *)
    cur=$(api "$URL/qualityprofile")
    jq -r '.[] | "profile \(.id) \(.name): upgradeAllowed=\(.upgradeAllowed)"' <<<"$cur"
    [[ ${1:-} == --apply ]] || { echo "dry run: pass --apply"; exit 0; }
    [[ -s $BEFORE ]] || echo "$cur" > "$BEFORE"
    jq -c '.[] | select(.upgradeAllowed == true) | .upgradeAllowed = false' <<<"$cur" | while read -r p; do
      id=$(jq -r .id <<<"$p"); api -X PUT "$URL/qualityprofile/$id" -d "$p" >/dev/null && echo "profile $id: upgrades off"
    done ;;
esac
