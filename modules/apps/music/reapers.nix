# The cluster's python CronJobs as systemd services + timers running the SAME scripts
# (modules/apps/music/scripts/, copied from the ConfigMaps; the private-tracker default list
# was removed from the scripts and comes from the sops env file instead). Same schedules.
#
#   seed-reaper                 05:40 daily  remove music torrents (+files) once imported
#                                            (hardlinked into the library) AND seeded
#                                            14 days (30 days on protected trackers).
#                                            The cluster ran this as a DRY RUN (APPLY=0,
#                                            ratio >= 1.0); the owner policy replaces both.
#   music-import-ledger         every 15 min  append cellarr's downloadImported history events (download id /
#                                            infohash + time) to /var/lib/music-imports/ledger.jsonl; the
#                                            reapers' "imported" test (no hardlinks across datasets)
#   qbit-stalled-reaper         every 15 min remove stalledDL torrents after STALL_HOURS
#   qbit-dead-pruner            every 30 min remove dead swarms (checks the Lidarr queue first)
#   qbit-protected-forcestart   every 10 min force-start protected-tracker torrents so the
#                                            queue never stops them announcing
#   lidarr-search-sniper        hourly :17   AlbumSearch for the 10 least recently searched missing albums
#                                            (cellarr has no "SearchSniper" command; not run during the migration or a stream)
#   lidarr-slskd-stale-reaper   every 30 min drop Soulseek queue entries queued at 0% for 7 days
#                                            (queue hygiene; NOT the import cleanup, see retention.nix)
#
# Shared env file (sops template reapers.env, names only): QBIT_USER, QBIT_PASS, LIDARR_API_KEY
# (the cellarr API key), PROTECTED_TRACKERS (comma separated tracker domains to protect).
{ config, lib, pkgs, ... }:
let
  nsAddr = config.vpnNamespaces.airvpn.namespaceAddress;
  envFile = config.sops.templates."reapers.env".path;

  mk = name: { script, calendar, env ? { }, description, state ? null }: {
    services.${name} = {
      inherit description;
      after = [ "airvpn.service" "podman-cellarr.service" ];
      unitConfig.RequiresMountsFor = [ "/tank/media" ];
      environment = {
        QBIT_URL = "http://${nsAddr}:8080";
        # Only these qBittorrent categories are managed (the game installer uses "games").
        QBIT_CATEGORIES = "music";
        LIDARR_URL = "http://127.0.0.1:8686";
        PYTHONDONTWRITEBYTECODE = "1";
      } // env;
      serviceConfig = {
        Type = "oneshot";
        User = "media";
        Group = "media";
        EnvironmentFile = envFile;
        ExecStart = "${pkgs.python3}/bin/python3 -u ${script}";
        Nice = 10;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      } // lib.optionalAttrs (state != null) { StateDirectory = state; StateDirectoryMode = "0755"; };
    };
    timers.${name} = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = calendar;
        Persistent = true;
      };
    };
  };

  jobs = [
    (mk "seed-reaper" {
      description = "Remove imported music torrents after the seeding window";
      script = ./scripts/seed-reaper.py;
      calendar = "*-*-* 05:40:00";
      env = {
        LEDGER = "/var/lib/music-imports/ledger.jsonl";
        QBIT_CATEGORY = "music";
        MIN_RATIO = "0";
        MIN_SEED_DAYS = "14";
        PROTECTED_MIN_SEED_DAYS = "30";
        APPLY = "1";
      };
    })
    (mk "music-import-ledger" {
      description = "Record cellarr's finished imports in the import ledger (what the reapers treat as imported)";
      script = ./scripts/music-import-ledger.py;
      calendar = "*:0/15";
      env = { LEDGER = "/var/lib/music-imports/ledger.jsonl"; };
      state = "music-imports";
    })
    (mk "qbit-stalled-reaper" {
      description = "Remove stalled downloading torrents";
      script = ./scripts/qbit-stalled-reaper.py;
      calendar = "*:0/15";
      env = { STALL_HOURS = "3"; STALLED_STATES = "stalledDL"; APPLY = "1"; };
    })
    (mk "qbit-dead-pruner" {
      description = "Prune dead torrent swarms";
      script = ./scripts/qbit-dead-pruner.py;
      calendar = "*:0/30";
      env = { APPLY = "true"; DEAD_HOURS = "6"; META_HOURS = "24"; DEAD_PCT = "10"; MAX_REMOVE = "25"; };
    })
    (mk "qbit-protected-forcestart" {
      description = "Force-start protected-tracker torrents";
      script = ./scripts/qbit-protected-forcestart.py;
      calendar = "*:0/10";
    })
    (mk "lidarr-search-sniper" {
      description = "Search a rotating batch of missing albums in cellarr (old lidarr-search-sniper)";
      script = ./scripts/lidarr-search-sniper.py;
      calendar = "*:17:00";
      env = { BATCH = "10"; STATE_FILE = "/var/lib/lidarr-search-sniper/state.json"; };
      state = "lidarr-search-sniper";
    })
    (mk "lidarr-slskd-stale-reaper" {
      description = "Remove stale queued Soulseek entries from the Lidarr-compatible queue";
      script = ./scripts/lidarr-slskd-stale-reaper.py;
      calendar = "*:0/30";
      env = { CLIENT_NAME = "Slskd2"; STALE_DAYS = "7"; MAX_REMOVE = "40"; APPLY = "true"; };
    })
  ];
in
{
  # Groups: qbittorrent-webui (QBITTORRENT_PASSWORD), lidarr-api (LIDARR_API_KEY) exist;
  # reapers/PROTECTED_TRACKERS (comma separated private-tracker domains) is added by hand.
  sops.secrets = lib.genAttrs [
    "qbittorrent-webui/QBITTORRENT_PASSWORD" "lidarr-api/LIDARR_API_KEY" "reapers/PROTECTED_TRACKERS"
  ] (_: { });
  sops.templates."reapers.env" = {
    # No restartUnits: the jobs are timer-driven oneshots that read the file on every run.
    content = ''
      QBIT_USER=travis
      QBIT_PASS=${config.sops.placeholder."qbittorrent-webui/QBITTORRENT_PASSWORD"}
      LIDARR_API_KEY=${config.sops.placeholder."lidarr-api/LIDARR_API_KEY"}
      PROTECTED_TRACKERS=${config.sops.placeholder."reapers/PROTECTED_TRACKERS"}
    '';
  };

  systemd.services = lib.mkMerge (map (j: j.services) jobs);
  systemd.timers = lib.mkMerge (map (j: j.timers) jobs);
}
