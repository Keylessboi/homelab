# Nightly automatic updates (docs/updates.md): flake.lock and container images, CI-gated, deployed only inside the
# maintenance window (homelab.maintenance.window), verified by the smoke test afterwards, automatically rolled back
# and reported when something got worse. A kernel/initrd change may reboot the machine inside the window when the
# TPM2 disk unlock is proven to survive it (homelab.updates.autoReboot).
#  - homelab-updates.timer ticks every 30 min; homelab-update-run acts once per day, only in the window, never
#    while the owner is gaming. It runs as the repo user, builds both configurations, commits with the trailer
#    "Homelab-Update: true" and pushes to master with the deploy key (CI, then GitOps).
#  - homelab-update-gate (used by modules/base/gitops.nix) holds update commits back until the window.
#  - homelab-update-verify (called by GitOps around the switch) judges the deploy and rolls back on regressions.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.updates;
  gitopsCfg = config.homelab.gitops;
  user = gitopsCfg.user;
  home = config.users.users.${user}.home;
  stateDir = "/var/lib/homelab-updates";
  deployKey = "${home}/.ssh/homelab-deploy";

  runtimePath = lib.makeBinPath ([ config.boot.zfs.package ] ++ (with pkgs; [ git openssh nix coreutils util-linux gnugrep gawk gnused findutils jq curl python3 cryptsetup procps ]))
    + ":/run/wrappers/bin:/run/current-system/sw/bin";
  # The tools scripts/smoke-test.sh needs (same set as modules/base/smoke-scheduled.nix).
  smokePath = lib.makeBinPath (with pkgs; [ jq zstd openssl wireguard-tools curl coreutils gnugrep gawk gnused findutils util-linux iproute2 ])
    + ":/run/wrappers/bin:/run/current-system/sw/bin";

  exports = env: lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg (toString v)}") env);
  common = {
    UPD_STATE = stateDir;
    UPD_REPO = cfg.repo;
    UPD_BRANCH = gitopsCfg.branch;
    UPD_USER = user;
    UPD_SSH_KEY = deployKey;
    UPD_AUTOREBOOT = if cfg.autoReboot then "1" else "0";
  };

  gate = pkgs.writeShellScriptBin "homelab-update-gate" ''
    ${exports common}
    export PATH=${runtimePath}
    ${builtins.readFile ./updates/gate.sh}
  '';
  verifyPy = pkgs.writers.writePython3Bin "homelab-update-verify-py" { doCheck = false; } (builtins.readFile ./updates/verify.py);
  runPy = pkgs.writers.writePython3Bin "homelab-update-run-py" { doCheck = false; } (builtins.readFile ./updates/run.py);

  verify = pkgs.writeShellScriptBin "homelab-update-verify" ''
    ${exports (common // {
      UPD_GATE = "${gate}/bin/homelab-update-gate";
      UPD_SMOKE_PATH = smokePath;
      UPD_TOKEN_PATH = "${config.systemd.package}/lib/cryptsetup";
      UPD_CRYPT_DEV = "/dev/disk/by-partlabel/disk-nvme-luks";
    })}
    export PATH=${runtimePath}:$PATH
    exec ${verifyPy}/bin/homelab-update-verify-py "$@"
  '';
  runner = pkgs.writeShellScriptBin "homelab-update-run" ''
    ${exports (common // {
      UPD_GATE = "${gate}/bin/homelab-update-gate";
      UPD_VERIFY = "${verify}/bin/homelab-update-verify";
    })}
    export PATH=${runtimePath}:$PATH
    exec ${runPy}/bin/homelab-update-run-py "$@"
  '';
in
{
  options.homelab.updates = {
    enable = lib.mkEnableOption "nightly automatic updates (flake.lock + container images)" // { default = true; };
    autoReboot = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Reboot automatically, inside the maintenance window and never while gaming, after an update changed the
        kernel/initrd, but only when the TPM2 unlock of the root volume is proven to survive (token bound to PCR 7
        only and a live unseal test succeeds). Otherwise the reboot is skipped and the owner gets an ntfy push.
      '';
    };
    gate = lib.mkOption { type = lib.types.package; internal = true; readOnly = true; default = gate; description = "homelab-update-gate (used by GitOps)."; };
    verify = lib.mkOption { type = lib.types.package; internal = true; readOnly = true; default = verify; description = "homelab-update-verify (used by GitOps)."; };
    repo = lib.mkOption { type = lib.types.str; default = "/etc/nixos/homelab"; description = "GitOps checkout (scripts/smoke-test.sh, flagged list)."; };
  };

  config = lib.mkMerge [
    # The gate and the verifier are also used by GitOps, so they exist even when the nightly job is off.
    { environment.systemPackages = [ gate verify ]; }
    (lib.mkIf cfg.enable {
      environment.systemPackages = [ runner ];
      systemd.tmpfiles.rules = [ "d ${stateDir} 0755 ${user} ${user} -" ];
      systemd.services.homelab-updates = {
        description = "Nightly automatic update (flake.lock + container images), pushed to master";
        restartIfChanged = false;
        stopIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          User = user;
          ExecStart = "${runner}/bin/homelab-update-run";
          Environment = "HOME=${home}";
          Nice = 19;
          IOSchedulingClass = "idle";
          CPUSchedulingPolicy = "batch";
          TimeoutStartSec = "3h";
        };
      };
      systemd.timers.homelab-updates = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*:00,30:00";
          RandomizedDelaySec = "90s";
          Persistent = false;
        };
      };
    })
  ];
}
