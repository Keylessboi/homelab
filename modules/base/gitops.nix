# GitOps: the server deploys itself from GitHub. /etc/nixos/homelab is a git clone of the
# public repo; every few minutes homelab-gitops fetches master and, when it moved, checks
# the commit's CI, fast-forwards, builds and switches. GitHub is the source of truth:
#  - a change is made by pushing to master (from anywhere, including the on-server Claude and
#    the log watcher's auto-fix, which push from the clone with the write deploy key
#    ~travis/.ssh/homelab-deploy, set as core.sshCommand of the clone);
#  - uncommitted or unpushed edits in the clone stop the deploy (the unit fails and says why)
#    instead of being overwritten;
#  - a commit whose CI failed is not deployed; one whose CI is still running is retried
#    on the next run;
#  - a failed switch rolls back to the previous generation.
# Run now: `sudo systemctl start homelab-gitops`; log: `journalctl -u homelab-gitops`.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.gitops;
  repoDir = "/etc/nixos/homelab";
  stateDir = "/var/lib/homelab-gitops";

  deploy = pkgs.writeShellScript "homelab-gitops" ''
    set -euo pipefail
    cd ${repoDir}
    # The clone belongs to ${cfg.user} (who also pushes from it); git runs as that user so
    # root never leaves root-owned files in it. Only nixos-rebuild runs as root.
    git() { runuser -u ${cfg.user} -- env HOME=${config.users.users.${cfg.user}.home} git "$@"; }
    exec 9>${stateDir}/lock
    flock -n 9 || { echo "another deploy is running"; exit 0; }

    git fetch --quiet origin ${cfg.branch}
    head=$(git rev-parse HEAD)
    remote=$(git rev-parse origin/${cfg.branch})
    deployed=$(cat ${stateDir}/deployed 2>/dev/null || true)

    if [ -n "$(git status --porcelain)" ]; then
      echo "the clone has uncommitted changes; commit and push them (git status in ${repoDir})" >&2
      git status --short >&2
      exit 1
    fi
    if ! git merge-base --is-ancestor HEAD "$remote"; then
      echo "local commits not on origin/${cfg.branch}; push them (or reset) before deploys can resume" >&2
      git log --oneline "$remote"..HEAD >&2
      exit 1
    fi
    if [ "$head" = "$remote" ] && [ "$deployed" = "$remote" ]; then
      exit 0
    fi

    ${lib.optionalString cfg.requireCI ''
      # CI state of the commit (public repo: unauthenticated API, well under its rate limit).
      runs=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/${cfg.repo}/commits/$remote/check-runs") || {
        echo "could not read the CI status of $remote; retrying next run" >&2; exit 0; }
      total=$(jq '.total_count' <<<"$runs")
      pending=$(jq '[.check_runs[] | select(.status != "completed")] | length' <<<"$runs")
      failed=$(jq '[.check_runs[] | select(.status == "completed" and (.conclusion | IN("success","skipped","neutral") | not))] | length' <<<"$runs")
      if [ "$failed" -gt 0 ]; then
        echo "CI failed for $remote; not deploying it" >&2
        jq -r '.check_runs[] | "  \(.name): \(.conclusion)"' <<<"$runs" >&2
        exit 1
      fi
      if [ "$total" -eq 0 ] || [ "$pending" -gt 0 ]; then
        echo "CI for $remote not finished yet ($pending pending of $total); retrying next run"
        exit 0
      fi
    ''}

    git merge --quiet --ff-only "$remote"
    echo "deploying $(git log -1 --format='%h %s' "$remote")"
    cd ${stateDir}   # nixos-rebuild build leaves ./result here, not in the clone
    nixos-rebuild build --flake path:${repoDir}#${config.networking.hostName}
    if nixos-rebuild switch --flake path:${repoDir}#${config.networking.hostName}; then
      echo "$remote" > ${stateDir}/deployed
      echo "deployed $remote"
    else
      echo "switch failed for $remote; rolling back to the previous generation" >&2
      nixos-rebuild switch --rollback --no-reexec || true
      echo "$remote" > ${stateDir}/failed
      exit 1
    fi
  '';
in
{
  options.homelab.gitops = {
    enable = lib.mkEnableOption "auto-deploy from the GitHub repo" // { default = true; };
    repo = lib.mkOption { type = lib.types.str; default = "Keylessboi/homelab"; };
    branch = lib.mkOption { type = lib.types.str; default = "master"; };
    interval = lib.mkOption { type = lib.types.str; default = "5min"; };
    user = lib.mkOption { type = lib.types.str; default = "travis"; description = "Owner of the clone at ${repoDir}."; };
    requireCI = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Deploy a commit only after all its GitHub check runs succeeded.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.homelab-gitops = {
      description = "Deploy the homelab flake from GitHub (GitOps)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # The switch it runs replaces this unit: never restart or stop it for that.
      restartIfChanged = false;
      stopIfChanged = false;
      path = with pkgs; [ git openssh curl jq util-linux nix ]
        ++ [ "/run/current-system/sw" ];
      environment.HOME = "/root";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = deploy;
        StateDirectory = "homelab-gitops";
        TimeoutStartSec = "2h";
      };
    };
    systemd.timers.homelab-gitops = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitInactiveSec = cfg.interval;
        RandomizedDelaySec = "30s";
      };
    };
  };
}
