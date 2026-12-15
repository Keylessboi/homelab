# Scheduled smoke test (docs/testing.md, docs/log-watcher.md). Nothing that is wrong may stay unreported:
# scripts/smoke-test.sh --scheduled runs every `intervalHours` hours and once after every GitOps deploy,
# and `homelab-log-watcher --smoke` turns every FAIL and every WARN that is not "off by design"/TODO into an
# issue (complaint, ntfy push, auto-fix queue), deduplicated per check, auto-resolved when the check passes.
# The timer ticks every 30 minutes; the unit itself decides whether a run is due, so a skipped run (owner
# gaming) is retried 30 minutes later instead of waiting a whole interval.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.smokeScheduled;
  stateDir = "/var/lib/homelab-smoke";
  watcher = "/run/current-system/sw/bin/homelab-log-watcher";
  runner = pkgs.writeShellScript "homelab-smoke-scheduled" ''
    set -u
    export PATH=${lib.makeBinPath (with pkgs; [ jq zstd openssl wireguard-tools curl coreutils gnugrep gawk gnused findutils util-linux iproute2 sg3_utils ])}:/run/wrappers/bin:/run/current-system/sw/bin
    export SMOKE_BOOTSTRAPPED=1 SMOKE_REPO_DIR=${cfg.repo}
    S=${stateDir}
    now=$(date +%s)
    deployed=$(cat /var/lib/homelab-gitops/deployed 2>/dev/null || true)
    last=$(cat $S/last-start 2>/dev/null || echo 0)
    lastdep=$(cat $S/last-deployed 2>/dev/null || true)
    force=0; [ "''${1:-}" = --now ] && force=1

    if [ $force = 0 ]; then
      # Never while the owner is gaming (gaming mode, a Wolf session, or a WolfSteam_* container).
      if homelab-gaming-mode status 2>/dev/null | grep -Eq '"(active|gaming_mode)": true' \
         || podman ps --format '{{.Names}}' 2>/dev/null | grep -q '^WolfSteam_'; then
        echo "owner is gaming: skipped, retried on the next tick"; exit 0
      fi
      due=0
      [ $((now - last)) -ge $(( ${toString cfg.intervalHours} * 3600 )) ] && due=1
      # after a deploy: once the switch has settled (5 min)
      if [ "$deployed" != "$lastdep" ] && [ -n "$deployed" ] && \
         [ $((now - $(stat -c %Y /var/lib/homelab-gitops/deployed 2>/dev/null || echo $now))) -ge 300 ]; then due=1; fi
      [ $due = 1 ] || exit 0
    fi
    sleep 60   # a switch that just started this unit is still settling

    rm -f $S/results.jsonl
    echo $now > $S/last-start; echo "$deployed" > $S/last-deployed
    nice -n 19 ionice -c3 ${cfg.repo}/scripts/smoke-test.sh --scheduled --no-color --results $S/results.jsonl >/dev/null 2>&1
    [ -s $S/results.jsonl ] || { echo "smoke test produced no results" >&2; exit 1; }
    if grep -q '"status":"FAIL"' $S/results.jsonl; then
      # a FAIL that is fine two minutes later was a transient (service still starting): re-run once
      sleep 120
      nice -n 19 ionice -c3 ${cfg.repo}/scripts/smoke-test.sh --scheduled --no-color --results $S/confirm.jsonl >/dev/null 2>&1
      ${watcher} --smoke $S/results.jsonl --smoke-confirm $S/confirm.jsonl
    else
      rm -f $S/confirm.jsonl
      ${watcher} --smoke $S/results.jsonl
    fi
    # the failures are filed as issues above; the unit itself fails only when the machinery broke
    echo "pass=$(grep -c '"status":"PASS"' $S/results.jsonl) fail=$(grep -c '"status":"FAIL"' $S/results.jsonl) warn=$(grep -c '"status":"WARN"' $S/results.jsonl)"
  '';
in
{
  options.homelab.smokeScheduled = {
    enable = lib.mkEnableOption "scheduled smoke test whose FAIL/WARN results become issues" // { default = true; };
    intervalHours = lib.mkOption { type = lib.types.int; default = 6; description = "Hours between runs (plus one run after each deploy)."; };
    repo = lib.mkOption { type = lib.types.str; default = "/etc/nixos/homelab"; description = "Checkout holding scripts/smoke-test.sh (the GitOps clone)."; };
  };

  config = lib.mkIf (cfg.enable && config.homelab.logWatcher.enable) {
    systemd.tmpfiles.rules = [ "d ${stateDir} 0700 root root -" ];
    systemd.services.homelab-smoke-scheduled = {
      description = "Scheduled smoke test; failures and warnings become dashboard issues";
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${runner}";
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUSchedulingPolicy = "batch";
        MemoryMax = "1G";
        TimeoutStartSec = "25min";
      };
    };
    systemd.timers.homelab-smoke-scheduled = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "12min";
        OnUnitInactiveSec = "30min";
        RandomizedDelaySec = "1min";
      };
    };
  };
}
