# Memory-leak watch (docs/leakwatch.md): a sampler records anon memory of every system service and podman
# container, a detector flags steady growth (and OOM kills), the server agent diagnoses a flagged unit down to the
# leaking upstream code and writes a REDACTED draft; the dashboard card "Upstream drafts" posts it on the owner's
# click, or leakwatch posts it automatically when every safety gate holds. Same shape as log-watcher.nix.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.leakwatch;
  d = cfg.diag;
  user = config.homelab.agent.user;
  group = config.users.users.${user}.group;
  domain = config.homelab.apps.domain or "sandstorm.chat";
  hasNtfy = config.sops.secrets ? "octo/NTFY_URL";
  tokenPath = config.sops.secrets."github/UPSTREAM_ISSUE_TOKEN".path;

  # python files share one directory: redact.py and ghpost.py are imported by leakwatch.py and the dashboard
  leakLib = pkgs.runCommand "homelab-leakwatch-lib" { } ''
    mkdir -p $out
    cp ${./leakwatch/redact.py} $out/redact.py
    cp ${./leakwatch/ghpost.py} $out/ghpost.py
    cp ${./leakwatch/leakwatch.py} $out/leakwatch.py
    cp ${./leakwatch/diag.py} $out/diag.py
    cp ${./leakwatch/diag-prompt.md} $out/diag-prompt.md
  '';
  py = "${pkgs.python3}/bin/python3";

  normalUsers = lib.attrNames (lib.filterAttrs (_: u: u.isNormalUser or false) config.users.users);
  redactCfg = builtins.toJSON {
    domains = lib.unique ([ domain "sandstorm.chat" ] ++ cfg.redact.extraDomains);
    hosts = [ config.networking.hostName ];
    users = lib.unique (normalUsers ++ [ user "dev" ] ++ cfg.redact.extraUsers);
    terms = cfg.redact.extraTerms;
  };
  detectCfg = builtins.toJSON {
    keep_days = cfg.keepDays; window_h = cfg.windowHours; min_hours = cfg.minHours;
    min_growth_mib = cfg.minGrowthMiB; min_growth_pct = cfg.minGrowthPercent;
    min_tau = cfg.minMonotone; min_r2 = cfg.minLinearity; max_step_share = cfg.maxStepShare;
    ignore = cfg.ignoreUnits;
    big_ignore = lib.optionalString (cfg.bigUnits != [ ])
      "^(${lib.concatMapStringsSep "|" lib.escapeRegex cfg.bigUnits})$";
    diag_days = cfg.diagnoseEveryDays; diag_per_day = d.maxPerDay;
    auto_post = cfg.autoPost.enable; auto_post_days = cfg.autoPost.daysPerApp;
    never_repo = "Keylessboi/homelab";
  };
  exports = env: lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg (toString v)}") env);

  cli = pkgs.writeShellScriptBin "homelab-leakwatch" ''
    ${exports ({
      LEAK_CFG = detectCfg;
      LEAK_REDACT = redactCfg;
      LEAK_STATE = "/var/lib/homelab-leakwatch";
      LEAK_SYSTEMCTL = "${config.systemd.package}/bin/systemctl";
      LEAK_JOURNALCTL = "${config.systemd.package}/bin/journalctl";
      LEAK_DASH_DECISIONS = "/var/lib/private/homelab-dashboard/leak-decisions.jsonl";
      LEAK_NTFY_CONF = lib.optionalString (hasNtfy && config.sops.templates ? "log-watcher-ntfy.conf") config.sops.templates."log-watcher-ntfy.conf".path;
      LEAK_TOKEN_FILE = lib.optionalString cfg.tokenSecret tokenPath;
      SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
    })}
    export PATH=${lib.makeBinPath [ pkgs.curl pkgs.coreutils ]}:/run/current-system/sw/bin:$PATH
    exec ${py} ${leakLib}/leakwatch.py "$@"
  '';

  jemallocSo = "${pkgs.jemalloc}/lib/libjemalloc.so";
  diag = pkgs.writeShellScriptBin "homelab-leakdiag" ''
    ${exports {
      LD_PROMPT = "${leakLib}/diag-prompt.md";
      LD_AGENT = "${config.homelab.agent.package}/bin/homelab-agent-run";
      LD_REPO = config.homelab.logWatcher.autofix.repo;
      LD_TIMEOUT_MIN = d.timeoutMinutes;
      JEMALLOC_SO = jemallocSo;
      HOME = config.users.users.${user}.home;
    }}
    export PATH=/run/wrappers/bin:${lib.makeBinPath ([ pkgs.git pkgs.openssh pkgs.coreutils pkgs.util-linux pkgs.curl ] ++ d.tools)}:/etc/profiles/per-user/${user}/bin:/run/current-system/sw/bin:$PATH
    exec ${py} ${leakLib}/diag.py "$@"
  '';
in
{
  options.homelab.leakwatch = {
    enable = lib.mkEnableOption "memory-leak sampler, detector and diagnosis" // { default = true; };
    lib = lib.mkOption { type = lib.types.package; default = leakLib; readOnly = true; internal = true; };
    redactJson = lib.mkOption { type = lib.types.str; default = redactCfg; readOnly = true; internal = true; };
    interval = lib.mkOption { type = lib.types.str; default = "10min"; description = "Time between samples (and detector runs)."; };
    keepDays = lib.mkOption { type = lib.types.int; default = 7; description = "Days of samples kept."; };
    windowHours = lib.mkOption { type = lib.types.int; default = 72; description = "Look-back of the trend analysis."; };
    minHours = lib.mkOption { type = lib.types.int; default = 24; description = "Hours a unit must have run since its last (re)start before it can be flagged: a restart resets the trend."; };
    minGrowthMiB = lib.mkOption { type = lib.types.int; default = 200; description = "Absolute growth of anon memory (fitted over the run) needed to flag."; };
    minGrowthPercent = lib.mkOption { type = lib.types.int; default = 25; description = "Relative growth (against the start level) needed as well."; };
    minMonotone = lib.mkOption { type = lib.types.float; default = 0.8; description = "Mann-Kendall tau of the hourly medians (1 = strictly rising)."; };
    minLinearity = lib.mkOption { type = lib.types.float; default = 0.85; description = "R-squared of the robust (Theil-Sen) linear fit: rules out a staircase of loads and a saturating cache."; };
    maxStepShare = lib.mkOption { type = lib.types.float; default = 0.25; description = "No single hour-to-hour jump may be more than this share of the whole rise (one model load or warm-up is not a leak)."; };
    ignoreUnits = lib.mkOption {
      type = lib.types.str;
      default = "^(homelab-.*|user@.*|.*-trial.*|.*-test.*|lw-test.*|run-.*)\\.service$";
      description = "Python regex of units the detector never flags (generic: this host's own jobs and transient experiments; add real exceptions here, with a reason).";
    };
    bigUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Unit names that are big by design: never flagged `oversize` (growth and OOM checks still apply). Each
        module adds its own unit with a reason, e.g. a unit whose cgroup hosts a variable number of worker processes.
      '';
    };
    diagnoseEveryDays = lib.mkOption { type = lib.types.int; default = 7; description = "At most one diagnosis per unit in this many days."; };
    tokenSecret = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Declare the sops secret github/UPSTREAM_ISSUE_TOKEN (a fine-grained GitHub token with issue write on public
        repos) for the dashboard Post button and the automatic report. Set this to true only after the owner has added
        the key to secrets.yaml (secrets/README.md): declaring a key that is not in the file breaks activation.
      '';
    };
    autoPost = {
      enable = lib.mkOption { type = lib.types.bool; default = true; description = "Post confirmed leaks upstream without a click when every gate holds (needs the token); otherwise a draft + ntfy."; };
      daysPerApp = lib.mkOption { type = lib.types.int; default = 30; description = "At most one automatic report per unit in this many days."; };
    };
    redact = {
      extraDomains = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
      extraUsers = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
      extraTerms = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; description = "Words never to appear in an upstream draft (names, content titles)."; };
    };
    diag = {
      enable = lib.mkOption { type = lib.types.bool; default = true; description = "Let the server agent diagnose flagged units and write drafts."; };
      maxPerDay = lib.mkOption { type = lib.types.int; default = 2; description = "Diagnoses queued per UTC day."; };
      timeoutMinutes = lib.mkOption { type = lib.types.int; default = 90; description = "Hard time limit of one diagnosis run."; };
      tools = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = with pkgs; [ gh go jdk_headless nodejs py-spy memray heaptrack jemalloc gdb strace graphviz binutils file procps ];
        description = "Profiling and source tools put in the agent's PATH (Go pprof, JVM jcmd/jmap, Node, Python, native heaptrack/jemalloc). .NET tools (dotnet-gcdump, dotnet-counters) are not packaged in nixpkgs: add a package here if you provide one.";
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      environment.systemPackages = [ cli ] ++ lib.optional d.enable diag;
      systemd.tmpfiles.rules = [
        "d /var/lib/homelab-leakwatch 0755 root root -"
        "d /var/lib/homelab-leakwatch/queue 0755 ${user} ${group} -"
      ] ++ lib.optional d.enable "d /var/lib/homelab-leakdiag 0755 ${user} ${group} -";

      systemd.services.homelab-leakwatch = {
        description = "Sample memory per unit and flag steady growth (leak watch)";
        after = [ "systemd-journald.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${cli}/bin/homelab-leakwatch sample";
          ExecStartPost = "${cli}/bin/homelab-leakwatch detect";
          StateDirectory = "homelab-leakwatch";
          StateDirectoryMode = "0755";
          Nice = 15;
          IOSchedulingClass = "idle";
          CPUSchedulingPolicy = "idle";
          MemoryMax = "128M";
          TasksMax = 32;
          TimeoutStartSec = "3min";
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          ProtectKernelModules = true;
          RestrictRealtime = true;
          LockPersonality = true;
        };
      };
      systemd.timers.homelab-leakwatch = {
        wantedBy = [ "timers.target" ];
        timerConfig = { OnBootSec = "5min"; OnUnitInactiveSec = cfg.interval; RandomizedDelaySec = "30s"; };
      };
    })

    (lib.mkIf (cfg.enable && d.enable) {
      # Started by the detector (never scheduled). Runs as the repo user like homelab-autofix (sudo for
      # runtime work, the deploy key for pushes), so no NoNewPrivileges.
      systemd.services.homelab-leakdiag = {
        description = "Server agent diagnoses a flagged memory leak and writes a redacted upstream draft";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        restartIfChanged = false;
        stopIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          User = user;
          WorkingDirectory = "/var/lib/homelab-leakdiag";
          ExecStart = "${diag}/bin/homelab-leakdiag";
          Nice = 10;
          MemoryMax = "4G";
          TimeoutStartSec = "${toString (d.timeoutMinutes * d.maxPerDay + 10)}min";
        };
      };
    })

    (lib.mkIf (cfg.enable && cfg.tokenSecret) {
      sops.secrets."github/UPSTREAM_ISSUE_TOKEN" = { mode = "0400"; };
    })
  ];
}
