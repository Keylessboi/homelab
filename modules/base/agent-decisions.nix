# Decisions the owner has to make, presented as Artifacts (owner request 2026-12-11).
# When an agent job (or any agent session) reaches a choice that is the owner's, it writes the options up
# as a private claude.ai Artifact (Artifact tool, private by default) and registers the link here:
#
#   homelab-agent-decision ask  --job NAME --url https://claude.ai/... --title "Which backup host?"
#   homelab-agent-decision done --job NAME          # once the owner has answered
#   homelab-agent-decision list [--json]
#
# The record lands in /var/lib/homelab-agent-decisions/<job>.json; the dashboard status collector shows it
# under "Queues and jobs" with an "Open decision" link, and an issue is filed (source agent-jobs) so the
# owner gets the usual push. Only claude.ai links are accepted: the page must stay private to the owner
# and nothing else is published. Titles must not contain secrets or content names (the issue is shown on
# the dashboard).
{ config, lib, pkgs, ... }:
let
  user = config.homelab.agent.user;
  dir = "/var/lib/homelab-agent-decisions";
  tool = pkgs.writeShellScriptBin "homelab-agent-decision" ''
    set -euo pipefail
    export PATH=/run/wrappers/bin:${lib.makeBinPath [ pkgs.coreutils pkgs.jq ]}:/run/current-system/sw/bin:$PATH
    dir=${dir}
    usage() { echo "usage: homelab-agent-decision ask --job NAME --url https://claude.ai/... --title TEXT | done --job NAME | list [--json]" >&2; exit 2; }
    cmd=''${1:-}; [ $# -gt 0 ] && shift
    job="" url="" title="" json=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --job) job=''${2:-}; shift 2 ;;
        --url) url=''${2:-}; shift 2 ;;
        --title) title=''${2:-}; shift 2 ;;
        --json) json=1; shift ;;
        *) usage ;;
      esac
    done
    valid_job() { [[ "$job" =~ ^[A-Za-z0-9._-]{1,80}$ ]] || { echo "bad --job" >&2; exit 2; }; }
    case "$cmd" in
      ask)
        valid_job
        [[ "$url" =~ ^https://claude\.ai/[A-Za-z0-9/_.?=#-]+$ ]] || { echo "--url must be a claude.ai artifact link" >&2; exit 2; }
        [ -n "$title" ] && [ ''${#title} -le 160 ] || { echo "--title is required (max 160 chars)" >&2; exit 2; }
        tmp=$(mktemp "$dir/.$job.XXXXXX")
        jq -n --arg job "$job" --arg url "$url" --arg title "$title" --argjson at "$(date +%s)" \
          '{job: $job, url: $url, title: $title, asked: $at}' > "$tmp"
        chmod 0644 "$tmp"; mv "$tmp" "$dir/$job.json"
        sudo -n homelab-complaints add --source agent-jobs --app other --severity annoying \
          "Decision needed ($job): $title -> $url" >/dev/null 2>&1 \
          || echo "note: could not file the dashboard issue (sudo); the dashboard queue still shows it" >&2
        echo "registered decision for $job"
        ;;
      done)
        valid_job
        rm -f "$dir/$job.json"; echo "cleared decision for $job"
        ;;
      list)
        shopt -s nullglob; files=("$dir"/*.json)
        if [ "$json" = 1 ]; then jq -s . "''${files[@]}" 2>/dev/null || echo "[]"
        else for f in "''${files[@]}"; do jq -r '"\(.job)\t\(.title)\t\(.url)"' "$f"; done; fi
        ;;
      *) usage ;;
    esac
  '';
in
{
  environment.systemPackages = [ tool ];
  systemd.tmpfiles.rules = [ "d ${dir} 0755 ${user} root - -" ];
}
