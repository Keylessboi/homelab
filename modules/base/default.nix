{ ... }:
{
  imports = [
    ./nix.nix
    ./unfree.nix
    ./boot.nix
    ./networking.nix
    ./users.nix
    ./ssh.nix
    ./secrets.nix
    ./zfs.nix
    ./resources.nix
    ./gitops.nix
    ./claude-remote.nix
    ./tailscale.nix
    ./caddy.nix
    ./monitoring.nix
    ./maintenance.nix
    ./agent.nix
    ./agent-jobs.nix
    ./agent-decisions.nix
    ./log-watcher.nix
    ./smoke-scheduled.nix
    ./updates.nix
    ./leakwatch.nix
    ./devenv.nix
  ];
}
