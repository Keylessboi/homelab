# Admin dashboard + complaint form at dash.<domain>. One stdlib-only Python backend on
# 127.0.0.1 (see dashboard/server.py), computed on request with a ~3 s cache, no background work.
# Access: Authentik forward auth (l.protectedSite, no bypass paths) AND the backend itself
# requires the X-Authentik-Groups header to contain the admin group. Complaints are appended
# to /var/lib/homelab-dashboard/complaints.jsonl; the on-server Claude reads them with
# `homelab-complaints` (docs/dashboard.md). The Authentik side needs a proxy provider for the
# dash host (docs/dashboard.md).
{ config, lib, pkgs, ... }:
let
  l = import ./lib.nix { inherit lib; };
  cfg = config.homelab.dashboard;
  domain = config.homelab.apps.domain;
  host = "dash.${domain}";

  server = pkgs.writers.writePython3Bin "homelab-dashboard" { doCheck = false; }
    (builtins.readFile ./dashboard/server.py);
  scanner = pkgs.writers.writePython3Bin "homelab-storage-scan" { doCheck = false; }
    (builtins.readFile ./dashboard/storage_scan.py);
  cli = pkgs.writers.writePython3Bin "homelab-complaints" { doCheck = false; }
    (builtins.readFile ./dashboard/complaints.py);
in
{
  options.homelab.dashboard = {
    adminGroup = lib.mkOption {
      type = lib.types.str;
      default = "authentik Admins";
      description = "Authentik group allowed to use the dashboard (checked by the backend).";
    };
    port = lib.mkOption { type = lib.types.port; default = 8097; };
    apps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "authentik" "vaultwarden" "immich" "notesnook" "files" "navidrome" "cellarr"
        "octo" "qui" "qbittorrent" "slskd" "beets" "dashboard" "network" "other"
      ];
      description = "Choices of the 'which app' field of the complaint form.";
    };
    scanDatasets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "tank/apps" "tank/media" ];
      description = ''
        Datasets that hold several apps in one filesystem. homelab-storage-scan walks them once
        a day (idle IO, only when they changed by 1% or more or after 7 days) to give the
        dashboard per-folder sizes. Walking wakes the HDDs, so keep this list short.
      '';
    };
    mountpoints = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "/" "/nix" "/var" "/srv/apps" "/srv/scratch" "/tank" "/tank/media" "/tank/apps" "/tank/backups" ];
      description = "Mountpoints shown in the disk view (missing ones are skipped).";
    };
  };

  config = {
    # Read access to /run/wolf-pin (Moonlight pairing link, written by homelab-wolf-pin in gaming.nix).
    users.groups.wolf-pin = { };

    systemd.services.homelab-dashboard = {
      description = "Homelab admin dashboard";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      environment = {
        DASH_PORT = toString cfg.port;
        DASH_HOST = host;
        DASH_ADMIN_GROUP = cfg.adminGroup;
        DASH_APPS = builtins.toJSON cfg.apps;
        DASH_MOUNTS = builtins.toJSON cfg.mountpoints;
        DASH_WOLF_PIN = "/run/wolf-pin/latest.json";
        DASH_HTML = "${./dashboard/index.html}";
        DASH_STATE = "/var/lib/homelab-dashboard";
        DASH_TRIALS_HTML = "${./dashboard/trials.html}";
        DASH_TRIALS = "/var/lib/homelab-dashboard-trials";
        DASH_ZFS = "${config.boot.zfs.package}/bin/zfs";
        DASH_ZPOOL = "${config.boot.zfs.package}/bin/zpool";
        DASH_SYSTEMCTL = "${config.systemd.package}/bin/systemctl";
        # upstream drafts card + Post button (docs/leakwatch.md): shared redaction/posting code
        PYTHONPATH = "${config.homelab.leakwatch.lib}";
        DASH_LEAK_STATE = "/var/lib/homelab-leakwatch";
        LEAK_REDACT = config.homelab.leakwatch.redactJson;
        SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
      };
      serviceConfig = {
        ExecStart = "${server}/bin/homelab-dashboard";
        DynamicUser = true;
        SupplementaryGroups = [ "wolf-pin" ];
        StateDirectory = "homelab-dashboard";
        StateDirectoryMode = "0750";
      } // lib.optionalAttrs config.homelab.leakwatch.tokenSecret {
        # root reads the sops file, the unit only sees a private copy (never in the environment or a log)
        LoadCredential = "upstream-token:${config.sops.secrets."github/UPSTREAM_ISSUE_TOKEN".path}";
      } // {
        Restart = "on-failure";
        Nice = 10;
        MemoryMax = "64M";
        CPUQuota = "10%";
        TasksMax = 32;
        # Hardening (PrivateDevices stays off: zpool needs /dev/zfs; /proc must stay whole).
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        SystemCallFilter = [ "@system-service" "~@privileged" "~@resources" ];
        SystemCallArchitectures = "native";
        UMask = "0027";
      };
    };

    systemd.services.homelab-storage-scan = {
      description = "Per-folder storage sizes for the dashboard (gated, idle IO)";
      environment = {
        SCAN_DATASETS = builtins.toJSON cfg.scanDatasets;
        SCAN_OUT = "/var/lib/homelab-storage-scan/storage.json";
        SCAN_ZFS = "${config.boot.zfs.package}/bin/zfs";
        SCAN_MAX_SECONDS = "3600";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${scanner}/bin/homelab-storage-scan";
        StateDirectory = "homelab-storage-scan";
        StateDirectoryMode = "0755";
        TimeoutStartSec = "2h";
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUQuota = "25%";
        MemoryMax = "256M";
        # Root only to read every folder: read-only filesystem, no write or other capabilities.
        CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
        AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        SystemCallArchitectures = "native";
      };
    };
    systemd.timers.homelab-storage-scan = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 04:00:00";
        RandomizedDelaySec = "45min";
        Persistent = true;
      };
    };

    # Image codec trial results (evidence only, see docs/dashboard.md): written by hand by the
    # admin user, read and served (auth required) by the dashboard backend.
    systemd.tmpfiles.settings."10-dashboard-trials"."/var/lib/homelab-dashboard-trials".d = {
      user = "travis";
      group = "users";
      mode = "0755";
    };

    environment.systemPackages = [ cli ];

    services.caddy.virtualHosts.${host}.extraConfig = l.protectedSite {
      upstream = "127.0.0.1:${toString cfg.port}";
    };
  };
}
