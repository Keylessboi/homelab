# Log watcher + automatic diagnosis-and-fix (docs/log-watcher.md). Light on purpose: no Loki or
# agent, only journald (persistent, capped) and a timer that reads the new entries every few
# minutes. It files issues in the dashboard (homelab-complaints, source log-watcher), pushes to
# ntfy (the octo/NTFY_URL secret, through a sops template) and, when autofix is enabled, queues
# homelab-autofix, which runs the headless agent (homelab-agent-run, Claude by default) as the repo user in a fresh git worktree: it
# diagnoses, applies a runtime fix, commits the config fix and pushes it to master (GitOps
# deploys it after CI), then records the outcome on the issue.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.logWatcher;
  af = cfg.autofix;
  user = config.homelab.agent.user;
  home = config.users.users.${user}.home;
  hasNtfy = config.sops.secrets ? "octo/NTFY_URL";
  ntfyConf = config.sops.templates."log-watcher-ntfy.conf".path;

  ignoreFile = pkgs.writeText "log-watcher-ignore.txt"
    (builtins.readFile ./log-watcher/ignore.txt
      + "\n# homelab.logWatcher.ignore\n" + lib.concatStringsSep "\n" cfg.ignore + "\n");

  smokeIgnoreFile = pkgs.writeText "smoke-ignore.txt"
    (builtins.readFile ./log-watcher/smoke-ignore.txt
      + "\n# homelab.logWatcher.smokeIgnore\n" + lib.concatStringsSep "\n" cfg.smokeIgnore + "\n");

  watcherPy = pkgs.writers.writePython3Bin "homelab-log-watcher-py" { doCheck = false; }
    (builtins.readFile ./log-watcher/watcher.py);
  autofixPy = pkgs.writers.writePython3Bin "homelab-autofix-py" { doCheck = false; }
    (builtins.readFile ./log-watcher/autofix.py);

  exports = env: lib.concatStringsSep "\n"
    (lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg (toString v)}") env);

  watcherEnv = {
    LW_IGNORE_FILE = ignoreFile;
    LW_SMOKE_IGNORE_FILE = smokeIgnoreFile;
    LW_APPS = builtins.toJSON (config.homelab.dashboard.apps or [ "other" ]);
    LW_DEDUPE_HOURS = cfg.dedupeHours;
    LW_MAX_ENTRIES = cfg.maxEntriesPerRun;
    LW_RESTART_DELTA = cfg.restartThreshold;
    LW_NTFY_CONF = lib.optionalString hasNtfy ntfyConf;
    LW_AUTOFIX_QUEUE = lib.optionalString af.enable "/var/lib/homelab-autofix/queue";
  };
  autofixEnv = {
    AF_MAX_RUNS_PER_DAY = af.maxRunsPerDay;
    AF_MAX_FAILS = af.maxFailuresPerIssue;
    AF_TIMEOUT_MIN = af.timeoutMinutes;
    AF_REPO = af.repo;
    AF_PROMPT = ./log-watcher/autofix-prompt.md;
    AF_AGENT = "${config.homelab.agent.package}/bin/homelab-agent-run";   # backend: modules/base/agent.nix
    HOME = home;
  };
  toolPath = lib.makeBinPath [ pkgs.curl pkgs.coreutils pkgs.util-linux config.systemd.package ];

  # Same environment for the timer and for a manual run (sudo homelab-log-watcher --dry-run).
  watcher = pkgs.writeShellScriptBin "homelab-log-watcher" ''
    ${exports watcherEnv}
    export PATH=${toolPath}:/run/current-system/sw/bin:$PATH
    exec ${watcherPy}/bin/homelab-log-watcher-py "$@"
  '';
  autofix = pkgs.writeShellScriptBin "homelab-autofix" ''
    ${exports autofixEnv}
    export PATH=/run/wrappers/bin:${lib.makeBinPath [ pkgs.git pkgs.openssh pkgs.coreutils pkgs.util-linux ]}:/etc/profiles/per-user/${user}/bin:/run/current-system/sw/bin:$PATH
    exec ${autofixPy}/bin/homelab-autofix-py "$@"
  '';
in
{
  options.homelab.logWatcher = {
    enable = lib.mkEnableOption "journald log watcher (issues in the dashboard, ntfy push)" // { default = true; };
    interval = lib.mkOption {
      type = lib.types.str;
      default = "3min";
      description = "Time between runs (a timer starts the next run this long after the previous one ended).";
    };
    ignore = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "^someunit\\.service: .*harmless text" ];
      description = ''
        Extra Python regexes (searched in "<unit>: <message>") for lines that are never an issue.
        The shared list with the reasons is modules/base/log-watcher/ignore.txt.
      '';
    };
    smokeIgnore = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "report-only: qbit\\.port" ];
      description = "Extra smoke-test acknowledgements (check-name regexes, optional report-only: prefix); shared list: modules/base/log-watcher/smoke-ignore.txt.";
    };
    dedupeHours = lib.mkOption { type = lib.types.int; default = 12; description = "One issue per fingerprint per this many hours."; };
    maxEntriesPerRun = lib.mkOption { type = lib.types.int; default = 20000; description = "Journal entries read per run (the rest waits for the next run)."; };
    restartThreshold = lib.mkOption { type = lib.types.int; default = 3; description = "Automatic restarts of one service within one interval that count as a restart loop."; };

    journal = {
      maxUse = lib.mkOption { type = lib.types.str; default = "2G"; description = "journald SystemMaxUse."; };
      retention = lib.mkOption { type = lib.types.str; default = "30day"; description = "journald MaxRetentionSec."; };
    };

    autofix = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Run headless Claude on every new issue (diagnose, fix, push the config fix to master).";
      };
      maxRunsPerDay = lib.mkOption { type = lib.types.int; default = 6; description = "Auto-fix runs per UTC day."; };
      maxFailuresPerIssue = lib.mkOption { type = lib.types.int; default = 2; description = "Failed attempts per fingerprint before auto-fix gives up."; };
      timeoutMinutes = lib.mkOption { type = lib.types.int; default = 20; description = "Hard time limit of one run."; };
      repo = lib.mkOption { type = lib.types.str; default = "/etc/nixos/homelab"; description = "The git clone the worktrees are made from (see gitops.nix)."; };
    };
  };

  config = lib.mkMerge [
    {
      # Persistent journal with a cap, so the watcher, the dashboard and Claude have history.
      services.journald.settings.Journal = {
        Storage = "persistent";
        SystemMaxUse = cfg.journal.maxUse;
        MaxRetentionSec = cfg.journal.retention;
      };
    }

    (lib.mkIf cfg.enable {
      environment.systemPackages = [ watcher ] ++ lib.optional af.enable autofix;

      systemd.services.homelab-log-watcher = {
        description = "Scan new journal entries for errors and file issues";
        after = [ "systemd-journald.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${watcher}/bin/homelab-log-watcher";
          StateDirectory = "homelab-log-watcher";
          Nice = 15;
          IOSchedulingClass = "idle";
          CPUSchedulingPolicy = "idle";
          MemoryMax = "128M";
          TasksMax = 32;
          TimeoutStartSec = "3min";
          ProtectSystem = "full";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          ProtectKernelModules = true;
          ProtectControlGroups = true;
          RestrictRealtime = true;
          LockPersonality = true;
        };
      };
      systemd.timers.homelab-log-watcher = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "4min";
          OnUnitInactiveSec = cfg.interval;
          RandomizedDelaySec = "15s";
        };
      };
    })

    # Notifications reuse the octo/NTFY_URL secret (declared in modules/apps/music/octo.nix): the
    # template is a curl config file, so the URL never appears in a command line or a log.
    (lib.mkIf (cfg.enable && hasNtfy) {
      sops.templates."log-watcher-ntfy.conf" = {
        mode = "0400";
        content = ''
          url = "${config.sops.placeholder."octo/NTFY_URL"}"
        '';
      };
    })

    (lib.mkIf (cfg.enable && af.enable) {
      systemd.tmpfiles.rules = [
        "d /var/lib/homelab-autofix 0755 ${user} ${config.users.users.${user}.group} -"
        "d /var/lib/homelab-autofix/queue 0755 ${user} ${config.users.users.${user}.group} -"
      ];

      # Started (never scheduled) by the watcher. Runs as the repo owner: it needs sudo (runtime
      # fixes, homelab-complaints) and the deploy key (push), so no NoNewPrivileges here.
      systemd.services.homelab-autofix = {
        description = "Claude diagnoses and fixes issues found by the log watcher";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        # A GitOps switch (triggered by this unit's own push) must not kill a running attempt.
        restartIfChanged = false;
        stopIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          User = user;
          WorkingDirectory = "/var/lib/homelab-autofix";
          ExecStart = "${autofix}/bin/homelab-autofix";
          Nice = 10;
          MemoryMax = "2G";
          TimeoutStartSec = "${toString (af.timeoutMinutes * af.maxRunsPerDay + 10)}min";
        };
      };
    })
  ];
}
