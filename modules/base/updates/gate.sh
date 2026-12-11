# homelab-update-gate: which commits of a range are automatic-update commits, and how far GitOps may deploy.
#   homelab-update-gate list   BASE TARGET   update commits in BASE..TARGET (oldest first) that are not reverted
#   homelab-update-gate target BASE REMOTE   commit GitOps may deploy up to: REMOTE, or the parent of the first update
#                                            commit while we are outside the maintenance window or the owner is gaming
#   homelab-update-gate held   BASE REMOTE   exit 0 when an update commit in the range is being held back
# An update commit carries the trailer "Homelab-Update: true". A commit with the trailer "Homelab-Update-Reverted: <hash>"
# cancels it (prefix match). A commit recorded in $UPD_STATE/rolled-back (rolled back but not reverted in git) is always held.
set -euo pipefail
repo=${UPD_REPO:-/etc/nixos/homelab}
state=${UPD_STATE:-/var/lib/homelab-updates}
g() { git -c safe.directory='*' -C "$repo" "$@"; }

update_commits() {   # BASE TARGET -> "hash<TAB>rolledback(0/1)" per live update commit, oldest first
  local base=$1 target=$2 rows reverted
  rows=$(g log --reverse --format='%H%x09%(trailers:key=Homelab-Update,valueonly,separator=%x2C)%x09%(trailers:key=Homelab-Update-Reverted,valueonly,separator=%x2C)' "$base..$target")
  reverted=$(awk -F'\t' '$3 != "" {n = split($3, a, ","); for (i = 1; i <= n; i++) {gsub(/[ \r]/, "", a[i]); print a[i]}}' <<<"$rows")
  awk -F'\t' -v rev="$reverted" -v rb="$(cat "$state/rolled-back" 2>/dev/null | tr '\n' ' ')" '
    BEGIN { n = split(rev, r, "\n"); m = split(rb, b, " ") }
    $2 ~ /true/ {
      skip = 0
      for (i = 1; i <= n; i++) if (r[i] != "" && index($1, r[i]) == 1) skip = 1
      if (skip) next
      held = 0
      for (i = 1; i <= m; i++) if (b[i] == $1) held = 1
      print $1 "\t" held
    }' <<<"$rows"
}

gaming() {
  homelab-gaming-mode status 2>/dev/null | grep -Eq '"(active|gaming_mode)": true' && return 0
  if [ "$(id -u)" = 0 ]; then podman ps --format '{{.Names}}' 2>/dev/null; else sudo -n podman ps --format '{{.Names}}' 2>/dev/null; fi | grep -q '^WolfSteam_'
}

mode=${1:-}; base=${2:-}; target=${3:-}
[ -n "$base" ] && [ -n "$target" ] || { echo "usage: homelab-update-gate list|target|held BASE TARGET" >&2; exit 2; }
case "$mode" in
  list) update_commits "$base" "$target" | cut -f1 ;;
  target|held)
    first=$(update_commits "$base" "$target" | head -1)
    hold=0; stop=""
    if [ -n "$first" ]; then
      hash=${first%%$'\t'*}; rolled=${first##*$'\t'}
      if [ "$rolled" = 1 ] || ! homelab-maintenance-window --quiet || gaming; then hold=1; stop=$(g rev-parse "$hash^"); fi
    fi
    if [ "$mode" = held ]; then [ "$hold" = 1 ]; exit; fi
    if [ "$hold" = 1 ]; then echo "$stop"; else echo "$target"; fi ;;
  *) echo "usage: homelab-update-gate list|target|held BASE TARGET" >&2; exit 2 ;;
esac
