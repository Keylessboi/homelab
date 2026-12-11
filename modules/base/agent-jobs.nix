# Durable agent job queue: work for the on-server agent that must survive usage limits,
# reboots and an absent owner. A job is a Markdown prompt committed to agent-jobs/ in this
# repo (GitOps puts it on the server). A timer runs the oldest unfinished job through
# `homelab-agent-run` (so the backend stays swappable). If the run stops on a usage/rate
# limit, the job stays queued and is retried after the reset time the CLI printed (or
# 30 min); other failures back off 1 h, up to `maxAttempts`. Each attempt starts a fresh
# session, so job prompts must say how to resume (check git, branches and the job's report).
# One job at a time, never while the owner is gaming. State: /var/lib/homelab-agent-jobs.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.agent.jobs;
  user = config.homelab.agent.user;
  home = config.users.users.${user}.home;
  runner = pkgs.writeShellScript "homelab-agent-jobs" ''
    set -uo pipefail
    export HOME=${home}
    export PATH=/run/wrappers/bin:${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.procps pkgs.git pkgs.findutils ]}:/run/current-system/sw/bin:$PATH
    jobs=${cfg.dir}; st=/var/lib/homelab-agent-jobs
    mkdir -p "$st/done" "$st/failed" "$st/logs" "$st/next" "$st/attempts"
    now=$(date +%s)
    # One agent session at a time; none while the owner is gaming.
    if pgrep -u ${user} -f 'claude -p' >/dev/null; then echo "an agent session is running; later"; exit 0; fi
    if sudo -n podman ps --format '{{.Names}}' 2>/dev/null | grep -q '^WolfSteam_'; then echo "owner is gaming; later"; exit 0; fi
    for job in $(find "$jobs" -maxdepth 1 -name '*.md' ! -name 'README.md' 2>/dev/null | sort); do
      name=$(basename "$job" .md)
      [ -e "$st/done/$name" ] || [ -e "$st/failed/$name" ] && continue
      next=$(cat "$st/next/$name" 2>/dev/null || echo 0)
      [ "$now" -lt "$next" ] && { echo "$name: waiting until $(date -d @"$next")"; exit 0; }
      n=$(( $(cat "$st/attempts/$name" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$st/attempts/$name"
      log="$st/logs/$name.$n.log"; work=${home}/agent-jobs/$name; mkdir -p "$work"
      echo "$name: attempt $n (log $log)"
      homelab-agent-run --prompt-file "$job" --cwd "$work" --max-minutes ${toString cfg.maxMinutes} --max-budget-usd ${lib.escapeShellArg cfg.maxBudgetUsd} > "$log" 2>&1
      rc=$?
      tailtxt=$(tail -c 20000 "$log")
      if printf '%s' "$tailtxt" | grep -qiE "hit your .*limit|usage limit|rate_limit|\"status\": *429"; then
        reset=$(printf '%s' "$tailtxt" | grep -oiE 'resets [0-9]{1,2}(:[0-9]{2})? ?[ap]m' | tail -1 | sed -E 's/resets //I')
        t=""; [ -n "$reset" ] && t=$(date -d "$reset" +%s 2>/dev/null) && [ "$t" -le "$now" ] && t=$((t + 86400))
        echo $(( ''${t:-$((now + 1800))} + 120 )) > "$st/next/$name"
        echo "$name: usage limit; retry after $(date -d @"$(cat "$st/next/$name")")"
        echo "$n" | awk '{print $1-1}' > "$st/attempts/$name"   # limits do not count as attempts
      elif [ "$rc" = 0 ]; then
        date -Is > "$st/done/$name"; echo "$name: done"
      elif [ "$n" -ge ${toString cfg.maxAttempts} ]; then
        date -Is > "$st/failed/$name"; echo "$name: failed after $n attempts (rc $rc)"
        command -v homelab-complaints >/dev/null && sudo -n homelab-complaints add --source agent-jobs "agent job $name failed $n times; see $log" || true
      else
        echo $((now + 3600)) > "$st/next/$name"; echo "$name: rc $rc; retry in 1 h"
      fi
      exit 0   # at most one job per run
    done
  '';
in
{
  options.homelab.agent.jobs = {
    enable = lib.mkEnableOption "the durable agent job queue (agent-jobs/*.md)" // { default = true; };
    dir = lib.mkOption { type = lib.types.str; default = "/etc/nixos/homelab/agent-jobs"; description = "Where job prompts live (the GitOps clone)."; };
    interval = lib.mkOption { type = lib.types.str; default = "*:0/15"; description = "How often the queue is checked."; };
    maxMinutes = lib.mkOption { type = lib.types.int; default = 300; description = "Wall-clock cap per attempt."; };
    maxBudgetUsd = lib.mkOption { type = lib.types.str; default = "40"; description = "claude --max-budget-usd per attempt (jobs are long)."; };
    maxAttempts = lib.mkOption { type = lib.types.int; default = 5; description = "Non-limit failures before a job is marked failed."; };
  };
  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [ "d /var/lib/homelab-agent-jobs 0750 ${user} - -" ];
    systemd.services.homelab-agent-jobs = {
      description = "Run queued agent jobs (resumes after usage limits)";
      serviceConfig = { Type = "oneshot"; User = user; ExecStart = runner; };
      # A GitOps switch must not kill a running attempt.
      restartIfChanged = false;
      stopIfChanged = false;
    };
    systemd.timers.homelab-agent-jobs = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = cfg.interval; Persistent = true; RandomizedDelaySec = "60"; };
    };
  };
}
