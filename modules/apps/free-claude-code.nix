# Free Claude Code (github.com/Alishahryar1/free-claude-code): a local proxy that serves the Anthropic API from
# other model providers, so Claude Code on this server (and the owner's other machines) can run on them.
# Details and operations: docs/free-claude-code.md.
#
#  127.0.0.1:8082  the app (admin UI + API). Only caddy, root and its own user may connect (nftables below),
#                  because upstream trusts every loopback caller with the admin UI.
#  127.0.0.1:8083  Caddy, API paths only. Local clients use it, and `tailscale serve` offers it to the tailnet.
#  claude-proxy.<domain>  the admin UI only, behind Authentik (group "authentik Admins",
#                  scripts/authentik-claude-proxy.py). The API is not served on the public name.
#
# Clients are only rerouted once a provider answers (`homelab-claude-proxy`), so an unconfigured proxy never
# breaks the agent jobs. Claude Code Remote Control is never rerouted: it needs the claude.ai login.
{ config, lib, pkgs, inputs, ... }:
let
  cfg = config.homelab.freeClaudeCode;
  domain = config.homelab.apps.domain;
  host = "claude-proxy.${domain}";
  l = import ./lib.nix { inherit lib; };
  state = "/srv/apps/free-claude-code";
  client = "/var/lib/fcc-client";
  port = 8082;
  apiPort = 8083;
  venv = import ./free-claude-code-package.nix { inherit lib pkgs inputs; };
  claudeBin = "${pkgs.claude-code}/bin/claude";
  # The Copilot sign-in runs this CLI, and upstream accepts exactly the version its SDK is pinned to
  # (providers/github_copilot/native_cli.py): bump both together with fcc-src.
  copilot = pkgs.github-copilot-cli.overrideAttrs (_: rec {
    version = "1.0.83";
    src = pkgs.fetchurl {
      url = "https://github.com/github/copilot-cli/releases/download/v${version}/github-copilot-${version}-linux-x64.tgz";
      hash = "sha256-iI+Pu0V1wzWvukqIY8ZH7wT4HlEkx8eUvcrukMX6RQM=";
    };
  });

  # `claude` on this server: goes through the proxy while the switch file exists.
  claudeWrapper = lib.hiPrio (pkgs.writeShellScriptBin "claude" ''
    case "''${1:-}" in
      remote-control|auth|setup-token|update|install|mcp|plugin|doctor) exec ${claudeBin} "$@" ;;
    esac
    # HOMELAB_CLAUDE_DIRECT=1 goes to Anthropic for one command.
    if [ -e ${client}/enabled ] && [ "''${HOMELAB_CLAUDE_DIRECT:-}" != 1 ]; then
      token=$(cat ${client}/token) || { echo "claude: cannot read the proxy token (group fcc-clients; log in again), or set HOMELAB_CLAUDE_DIRECT=1" >&2; exit 1; }
      unset ANTHROPIC_API_KEY
      export ANTHROPIC_BASE_URL=http://127.0.0.1:${toString apiPort}
      export ANTHROPIC_AUTH_TOKEN="$token"
      export CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1
      export CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1
      export CLAUDE_CODE_AUTO_COMPACT_WINDOW=190000
      export CLAUDE_ENABLE_STREAM_WATCHDOG=0 CLAUDE_ENABLE_BYTE_WATCHDOG=0 API_FORCE_IDLE_TIMEOUT=0
      export API_TIMEOUT_MS=2147483647
    fi
    exec ${claudeBin} "$@"
  '');

  ctl = pkgs.writeShellScriptBin "homelab-claude-proxy" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.jq ]}:$PATH
    [ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
    # One small real request through the proxy: true only if a provider actually answers.
    probe() {
      curl -fsS --max-time 90 -o /dev/null -H @<(printf 'Authorization: Bearer %s' "$(cat ${client}/token)") \
        -H 'content-type: application/json' -H 'anthropic-version: 2023-06-01' \
        -d '{"model":"claude-sonnet-4-6","max_tokens":16,"messages":[{"role":"user","content":"Reply with: ok"}]}' \
        http://127.0.0.1:${toString apiPort}/v1/messages
    }
    case "''${1:-status}" in
      on) probe || { echo "no provider answers yet; set one up at https://${host}/admin" >&2; exit 1; }
          rm -f ${client}/held; touch ${client}/enabled; echo "claude now uses the proxy" ;;
      off) rm -f ${client}/enabled; touch ${client}/held; echo "claude now uses Anthropic directly (stays off until 'on')" ;;
      auto) # after every admin UI change; never overrides an explicit `off`
          [ -e ${client}/held ] || [ -e ${client}/enabled ] && exit 0
          if probe 2>/dev/null; then touch ${client}/enabled; echo "a provider answers: claude now uses the proxy"; fi ;;
      status) if [ -e ${client}/enabled ]; then echo on; else echo off; fi ;;
      *) echo "usage: homelab-claude-proxy on|off|status" >&2; exit 2 ;;
    esac
  '';

  # First start: a random API token. Every start: hand the current token to the client group.
  prepare = pkgs.writeShellScript "fcc-prepare" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnused ]}
    umask 077
    env=${state}/.fcc/.env
    if [ ! -e "$env" ]; then
      mkdir -p ${state}/.fcc
      printf 'ANTHROPIC_AUTH_TOKEN=%s\n' "$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')" > "$env"
    fi
  '';
  publish = pkgs.writeShellScript "fcc-publish-token" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnused ]}
    token=$(sed -n "s/^ANTHROPIC_AUTH_TOKEN=//p" ${state}/.fcc/.env | tail -1 | sed "s/^[\"']//; s/[\"']$//")
    [ -n "$token" ] || { echo "no API token in the proxy configuration" >&2; exit 1; }
    umask 027
    printf '%s\n' "$token" > ${client}/token.new
    chgrp fcc-clients ${client}/token.new
    chmod 0640 ${client}/token.new
    mv ${client}/token.new ${client}/token
  '';
in
{
  options.homelab.freeClaudeCode = {
    enable = lib.mkEnableOption "the Free Claude Code proxy" // { default = true; };
    clientUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ config.homelab.agent.user "dev" ];
      description = "Users whose `claude` may use the proxy (they can read its API token).";
    };
  };

  config = lib.mkIf cfg.enable {
    homelab.unfreePackages = [ "github-copilot-cli" ];
    users.groups.fcc.gid = 10002;
    users.groups.fcc-clients.members = lib.unique cfg.clientUsers;
    users.users.fcc = { isSystemUser = true; uid = 10002; group = "fcc"; home = state; };
    systemd.tmpfiles.settings."10-fcc" = {
      "${state}".d = { user = "fcc"; group = "fcc"; mode = "0700"; };
      "${client}".d = { user = "root"; group = "fcc-clients"; mode = "0750"; };
    };

    systemd.services.free-claude-code = {
      description = "Free Claude Code proxy";
      path = [ copilot ];
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ state ];
      environment = {
        HOME = state;
        # Set here, so the admin UI shows them locked: it must not be able to listen elsewhere or drop auth.
        HOST = "127.0.0.1";
        PORT = toString port;
        PROXY_AUTH_ENABLED = "true";
        FCC_OPEN_BROWSER = "false";
      };
      serviceConfig = {
        User = "fcc";
        Group = "fcc";
        WorkingDirectory = state;
        ExecStartPre = [ "${prepare}" "+${publish}" ];
        ExecStart = "${venv}/bin/fcc-server";
        Restart = "always";
        RestartSec = 10;
        UMask = "0077";
        MemoryMax = "1G";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [ state ];
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        CapabilityBoundingSet = "";
        # The server itself has no business with the LAN, the tailnet or the VPN namespace; loopback stays open
        # for Caddy and for local model servers.
        IPAddressDeny = [ "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "100.64.0.0/10" "169.254.0.0/16" "fc00::/7" "fe80::/10" ];
        IPAddressAllow = [ "localhost" ];
      };
    };

    # A change saved in the admin UI: republish the token and, the first time a provider answers, switch over.
    systemd.paths.fcc-config = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = "${state}/.fcc/.env";
    };
    systemd.services.fcc-config = {
      description = "Free Claude Code: publish the token and switch clients once a provider answers";
      after = [ "free-claude-code.service" "caddy.service" ];
      serviceConfig.Type = "oneshot";
      script = ''
        ${publish}
        sleep 10 # the server restarts itself for some settings
        ${ctl}/bin/homelab-claude-proxy auto
      '';
    };

    environment.systemPackages = [ claudeWrapper ctl ];
    # Unattended agent jobs use the same wrapper.
    homelab.agent.claude.command = "${claudeWrapper}/bin/claude";

    networking.nftables.tables.fcc-admin-guard = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          oifname "lo" tcp dport ${toString port} meta skuid != { 0, ${toString config.users.users.caddy.uid}, ${toString config.users.users.fcc.uid} } reject with tcp reset
        }
      '';
    };

    services.caddy.virtualHosts.${host}.extraConfig = ''
      # Upstream only accepts loopback Host/Origin, so both are rewritten below; that would defeat its CSRF
      # check, hence foreign origins are refused here first.
      @foreign {
        header Origin *
        not header Origin https://${host}
      }
      ${l.outpostHandle}
      @root path /
      handle @root {
        redir * /admin
      }
      @admin path /admin /admin/*
      handle @admin {
        route { # written order: forward_auth would otherwise run before respond
          respond @foreign 403
          ${l.forwardAuth}
          reverse_proxy 127.0.0.1:${toString port} {
            header_up Host 127.0.0.1:${toString port}
            header_up Origin ^https://.*$ http://127.0.0.1:${toString port}
            header_up -X-Forwarded-For
            header_up -Cookie
            flush_interval -1
          }
        }
      }
      handle {
        respond 404
      }
    '';
    homelab.security.rateLimitedHosts = lib.mkOptionDefault [ "claude-proxy" ];

    # Explicit log name and mode 0640: the default (access-http:__:<port>.log, Caddy mode 0600) is unreadable for
    # CrowdSec (user crowdsec, group caddy), D-20261223-1.
    services.caddy.virtualHosts."http://:${toString apiPort}" = {
      logFormat = ''
        output file ${config.services.caddy.logDir}/access-claude-proxy-api.log {
          mode 0640
        }
        format json
      '';
      extraConfig = ''
        bind 127.0.0.1
        @api path /v1 /v1/* /v1beta/* /health
        handle @api {
          reverse_proxy 127.0.0.1:${toString port} {
            header_up -X-Forwarded-For
            flush_interval -1
          }
        }
        handle {
          respond 404
        }
      '';
    };

    # Tailnet only (WireGuard), token required; no firewall port is opened.
    systemd.services.fcc-tailnet = {
      description = "Offer the Claude proxy API to the tailnet";
      wantedBy = [ "multi-user.target" ];
      after = [ "tailscaled.service" "caddy.service" ];
      wants = [ "tailscaled.service" ];
      path = [ config.services.tailscale.package ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # At boot tailscaled is "started" before its backend is up; `tailscale serve` then fails with
        # "unexpected state: NoState" (D-20261223-2). Wait up to 90 s for Running, fail loudly after that.
        ExecStartPre = pkgs.writeShellScript "fcc-tailnet-wait" ''
          for _ in $(seq 90); do
            state=$(${config.services.tailscale.package}/bin/tailscale status --json 2>/dev/null \
              | ${pkgs.jq}/bin/jq -r '.BackendState // "NoState"' 2>/dev/null || echo NoState)
            [ "$state" = Running ] && exit 0
            sleep 1
          done
          echo "tailscaled backend not Running after 90 s (state: $state)" >&2
          exit 1
        '';
        TimeoutStartSec = 150;
        ExecStart = "${config.services.tailscale.package}/bin/tailscale serve --bg --tcp ${toString apiPort} tcp://127.0.0.1:${toString apiPort}";
        ExecStop = "${config.services.tailscale.package}/bin/tailscale serve --tcp=${toString apiPort} off";
      };
    };
  };
}
