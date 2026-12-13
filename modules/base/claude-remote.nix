# Claude Code Remote Control: keeps a `claude remote-control` server running as travis in
# the repo clone, so Claude on this machine can be used from claude.ai/code or the Claude
# mobile app ("homelab-server" environment) without SSH. Sessions start in /etc/nixos/homelab
# and follow its CLAUDE.md. Needs a one-time `claude` login as travis (done 2026-12-10).
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.claudeRemote;
  home = config.users.users.${cfg.user}.home;
in
{
  options.homelab.claudeRemote = {
    enable = lib.mkEnableOption "Claude Code Remote Control server" // { default = true; };
    user = lib.mkOption { type = lib.types.str; default = "travis"; };
    name = lib.mkOption { type = lib.types.str; default = "homelab-server"; };
    directory = lib.mkOption { type = lib.types.str; default = "/etc/nixos/homelab"; };
  };

  config = lib.mkIf cfg.enable {
    # Big by design: the cgroup holds the bridge (~90 MiB) plus every session it spawns (~100-350 MiB each),
    # their MCP servers and tool subprocesses, so it scales with the number of open sessions (leakdiag
    # 2026-12-13: 3 sessions + 1 MCP server = ~900 MiB anon, flat over 6 h). Growth and OOM checks still apply.
    homelab.leakwatch.bigUnits = [ "claude-remote-control.service" ];
    systemd.services.claude-remote-control = {
      description = "Claude Code Remote Control (claude.ai/code -> this server)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # A rebuild (including one a remote session triggers) must not kill the sessions.
      restartIfChanged = false;
      environment = {
        HOME = home;
        PATH = lib.mkForce "/run/wrappers/bin:${home}/.nix-profile/bin:/etc/profiles/per-user/${cfg.user}/bin:/run/current-system/sw/bin";
      };
      serviceConfig = {
        User = cfg.user;
        WorkingDirectory = cfg.directory;
        ExecStart = "${pkgs.claude-code}/bin/claude remote-control --name ${cfg.name} --spawn same-dir";
        # The TUI redraws ("space to show QR code ...") were ~60% of all journal lines. Drop
        # stdout, keep stderr; failures still show as unit state (log watcher: failed units).
        StandardOutput = "null";
        Restart = "always";
        # The CLI holds a per-folder lock for about a minute after an unclean exit.
        RestartSec = 90;
        KillMode = "mixed";
        TimeoutStopSec = 30;
      };
    };
  };
}
