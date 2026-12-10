# CrowdSec + HTTP rate limiting, ported from the previous cluster.
#
# Old setup (Traefik): every public host used a `crowdsec` bouncer middleware and the
# `rate-limit` middleware (average 100/s, burst 200, per source IP). `rate-limit-auth`
# (10/s, burst 20) existed but no ingress used it. CrowdSec ran as LAPI + agent reading
# Traefik access logs, collections traefik, http-cve, base-http-scenarios,
# whitelist-good-actors, two custom 401/403 POST brute-force scenarios and an owner-IP
# whitelist; the Central API was disabled.
#
# Now: CrowdSec engine reads Caddy's JSON access logs and sshd (journald); the nftables
# firewall bouncer drops banned IPs before they reach Caddy; the caddy-ratelimit plugin
# applies the old 100/s + burst 200 limit to every public vhost.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.security;
  domain = config.homelab.apps.domain;
  logDir = config.services.caddy.logDir;

  # Rate-limit snippet appended to each opted-in vhost (see rateLimitedHosts).
  # Traefik's average/burst (token bucket) maps to a sliding window of events = burst over
  # window = burst / average seconds (200 events per 2 s: 100/s sustained, 200 burst).
  rateLimitSnippet = name: { average ? 100, burst ? 200 }: ''
    rate_limit {
      zone ${name} {
        key    {client_ip}
        events ${toString burst}
        window ${toString (burst / average)}s
      }
    }
  '';

  hostsAbs = map (h: "${h}.${domain}") cfg.rateLimitedHosts;
in
{
  options.homelab.security = {
    rateLimitedHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "vaultwarden"
        "authentik"
        "immich"
        "navidrome"
        "lidarr"
        "octo"
        "qui"
        "notesnook-api"
        "notesnook-auth"
        "notesnook-events"
        "notesnook-mono"
        "notesnook-files"
        "files"
      ];
      description = ''
        Host labels (without the domain) whose Caddy vhost gets the access log and the
        rate limit. Same set the old Traefik `rate-limit` middleware covered, plus files.
        Subsonic paths (/rest, /share) are limited like everything else (as before); the
        100/s limit is far above what music clients do.
      '';
    };
    rateLimit = {
      average = lib.mkOption {
        type = lib.types.ints.positive;
        default = 100;
        description = "Sustained requests per second per client IP (old rate-limit: 100).";
      };
      burst = lib.mkOption {
        type = lib.types.ints.positive;
        default = 200;
        description = "Burst size per client IP (old rate-limit: 200).";
      };
    };
    whitelistIps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Extra IPs CrowdSec must never ban. The owner's public WAN addresses are NOT set here: they come
        from sops (crowdsec/OWNER_WAN_IPS) at runtime. Never put addresses in this repository.
      '';
    };
  };

  config = {
    # Pinned plugin; replace lib.fakeHash with the hash Nix prints on the first build.
    # Version is a pseudo-version of mholt/caddy-ratelimit master (2026-06-12, 5625512f24f6).
    services.caddy.package = pkgs.caddy.withPlugins {
      plugins = [ "github.com/mholt/caddy-ratelimit@v0.1.1-0.20260612195517-5625512f24f6" ];
      hash = "sha256-yGAm17xLjyGVPXuxHfFmaEBsYZf+BxPEF/YVSGAaDy0=";
    };

    # Access logs: one JSON file per vhost, group-readable by the crowdsec user. The
    # rate-limit snippet is appended to each vhost's extraConfig (merged as lines).
    # Third-party directive: Caddy needs its position in the handler chain.
    services.caddy.globalConfig = ''
      order rate_limit before basic_auth
    '';
    services.caddy.virtualHosts = lib.genAttrs hostsAbs (host: {
      logFormat = ''
        output file ${logDir}/access-${host}.log {
          mode 0640
        }
        format json
      '';
      extraConfig = rateLimitSnippet (lib.replaceStrings [ "." ] [ "_" ] host) cfg.rateLimit;
    });
    systemd.services.caddy.serviceConfig.UMask = "0027";
    systemd.services.crowdsec.unitConfig.RequiresMountsFor = [ "/srv/apps/crowdsec" ];

    # CrowdSec engine + local API on loopback; no Central API (as before).
    services.crowdsec = {
      enable = true;
      autoUpdateService = true;
      extraGroups = [ "caddy" ];
      readOnlyPaths = [ logDir ];
      hub.collections = [
        "crowdsecurity/linux"
        "crowdsecurity/sshd"
        "crowdsecurity/caddy"
        "crowdsecurity/http-cve"
        "crowdsecurity/base-http-scenarios"
        "crowdsecurity/whitelist-good-actors"
      ];
      settings = {
        # Decisions DB, hub and local API credentials on the NVMe dataset rpool/apps/crowdsec.
        config.config_paths.data_dir = "/srv/apps/crowdsec/data";
        acquisitions = [
          {
            source = "file";
            filenames = [ "${logDir}/access-*.log" ];
            force_inotify = true;
            labels.type = "caddy";
          }
          {
            source = "journalctl";
            journalctl_filter = [ "_SYSTEMD_UNIT=sshd.service" ];
            labels.type = "syslog";
          }
        ];
        # The hub's crowdsecurity/http-generic-bf (capacity 5) bans after a handful of auth
        # failures; the old cluster replaced it with a looser copy (capacity 75, see the scenario
        # below), because mobile clients and app logins with a stale password retry in bursts.
        # The hub scenario stays loaded but only simulates (alert, no decision).
        simulation = {
          simulation = false;
          exclusions = [ "crowdsecurity/http-generic-bf" ];
        };
        # Ported custom scenarios (old crowdsec-scenarios ConfigMap).
        scenarios = [
          {
            type = "leaky";
            name = "custom/http-generic-bf-loose";
            description = "Detect generic http brute force (loose: capacity 75 instead of the hub's 5)";
            filter = "evt.Meta.service == 'http' && evt.Meta.sub_type == 'auth_fail'";
            groupby = "evt.Meta.source_ip";
            capacity = 75;
            leakspeed = "10s";
            blackhole = "1m";
            labels = {
              confidence = 3;
              spoofable = 0;
              classification = [ "attack.T1110" ];
              behavior = "http:bruteforce";
              label = "HTTP Bruteforce";
              service = "http";
              remediation = true;
            };
          }
          {
            type = "leaky";
            name = "custom/http-generic-401-bf";
            description = "Detect generic 401 Authorization error brute force";
            filter = "evt.Meta.log_type == 'http_access-log' && evt.Parsed.verb == 'POST' && evt.Meta.http_status == '401'";
            groupby = "evt.Meta.source_ip";
            capacity = 75;
            leakspeed = "10s";
            blackhole = "1m";
            labels = {
              confidence = 3;
              spoofable = 0;
              classification = [ "attack.T1110" ];
              behavior = "http:bruteforce";
              label = "HTTP Bruteforce";
              service = "http";
              remediation = true;
            };
          }
          {
            type = "leaky";
            name = "custom/http-generic-403-bf";
            description = "Detect generic 403 Forbidden error brute force";
            filter = "evt.Meta.log_type == 'http_access-log' && evt.Parsed.verb == 'POST' && evt.Meta.http_status == '403'";
            groupby = "evt.Meta.source_ip";
            capacity = 75;
            leakspeed = "10s";
            blackhole = "1m";
            labels = {
              confidence = 3;
              spoofable = 0;
              classification = [ "attack.T1110" ];
              behavior = "http:bruteforce";
              label = "HTTP Bruteforce";
              service = "http";
              remediation = true;
            };
          }
        ];
        # Never ban LAN/tailnet clients (old bouncer clientTrustedIPs) or the owner's WAN IPs.
        parsers.s02Enrich = [
          {
            name = "custom/trusted-networks";
            description = "Never ban LAN, tailnet or the owner's public addresses";
            whitelist = {
              reason = "trusted networks";
              ip = cfg.whitelistIps;
              cidr = [
                "127.0.0.0/8"
                "::1/128"
                "10.0.0.0/8"
                "172.16.0.0/12"
                "192.168.0.0/16"
                "100.64.0.0/10"
              ];
            };
          }
        ];
      };
    };

    # The owner's public WAN addresses (the household ISP flips between two) are in sops
    # (crowdsec/OWNER_WAN_IPS, comma separated) and rendered into their own parser file at runtime,
    # so the public repo carries no addresses. The old ConfigMap owner-ip-whitelist did the same job.
    sops.secrets."crowdsec/OWNER_WAN_IPS" = { };
    sops.templates."crowdsec-owner-whitelist.yaml" = {
      owner = config.services.crowdsec.user;
      group = config.services.crowdsec.group;
      restartUnits = [ "crowdsec.service" ];
      content = ''
        name: custom/owner-wan-whitelist
        description: "Never ban the owner's own public addresses"
        whitelist:
          reason: "owner public addresses"
          ip: [${config.sops.placeholder."crowdsec/OWNER_WAN_IPS"}]
      '';
    };
    systemd.tmpfiles.settings."10-crowdsec-owner-whitelist"."/etc/crowdsec/parsers/s02-enrich/owner-wan-whitelist.yaml"."L+".argument =
      config.sops.templates."crowdsec-owner-whitelist.yaml".path;

    # Firewall bouncer (nftables). The API key is crowdsec-bouncer-key/CROWDSEC_BOUNCER_KEY (same key the
    # cluster's Traefik bouncer used); the module's auto-register
    # path is disabled and the key is registered with the local API by the unit below.
    networking.nftables.enable = lib.mkDefault true;
    # Read by the bouncer service (it gets it via a systemd credential, root-owned file is fine).
    sops.secrets."crowdsec-bouncer-key/CROWDSEC_BOUNCER_KEY".restartUnits = [
      "crowdsec-firewall-bouncer-key.service"
      "crowdsec-firewall-bouncer.service"
    ];
    services.crowdsec-firewall-bouncer = {
      enable = true;
      registerBouncer.enable = false;
      secrets.apiKeyPath = config.sops.secrets."crowdsec-bouncer-key/CROWDSEC_BOUNCER_KEY".path;
      settings.mode = "nftables";
    };

    systemd.services.crowdsec-firewall-bouncer-key = {
      description = "Register the sops-provided firewall bouncer key with the CrowdSec API";
      wantedBy = [ "multi-user.target" ];
      before = [ "crowdsec-firewall-bouncer.service" ];
      requiredBy = [ "crowdsec-firewall-bouncer.service" ];
      after = [ "crowdsec.service" ];
      requires = [ "crowdsec.service" ];
      path = [ config.services.crowdsec.package pkgs.jq ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = config.services.crowdsec.user;
        Group = config.services.crowdsec.group;
        # cscli needs to read the key file; pass it via a credential owned by root.
        LoadCredential = "key:${config.sops.secrets."crowdsec-bouncer-key/CROWDSEC_BOUNCER_KEY".path}";
        Restart = "on-failure";
        RestartSec = "5s";
      };
      script = ''
        name=crowdsec-firewall-bouncer
        if cscli bouncers list -o json | jq -e --arg n "$name" 'any(.[]; .name == $n)' >/dev/null; then
          cscli bouncers delete "$name"
        fi
        cscli bouncers add "$name" -k "$(cat "$CREDENTIALS_DIRECTORY/key")" >/dev/null
      '';
    };
  };
}
