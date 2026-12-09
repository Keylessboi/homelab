# Secrets from Doppler (project kubernetes, config prd: the same source the k3s cluster
# synced with the Doppler operator). No secret value is ever in the repo or the Nix store.
#
# A read-only Doppler service token for kubernetes/prd is placed by the owner at
# /etc/doppler/token (root 0400, see secrets/README.md). doppler-secrets.service reads it
# into the DOPPLER_TOKEN environment variable (never argv, never logged), downloads the
# config as JSON and renders every declared secret to /run/secrets/<name>. Doppler's
# encrypted fallback file (/var/lib/doppler/fallback.json) is refreshed on each successful
# fetch and used when Doppler is unreachable, so boot works offline once it has been
# populated by a first online run.
#
# Refresh: doppler-secrets-refresh.timer re-renders every 15 minutes. It restarts NOTHING:
# a service sees a rotated value only after the owner restarts it.
#
# Not here: the ZFS tank key (/etc/zfs/keys/tank.key, local root-only file, see zfs.nix).
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.doppler;
  secretType = { name, config, ... }: {
    options = {
      format = lib.mkOption {
        type = lib.types.enum [ "env" "file" "template" ];
        default = "env";
        description = ''
          env: KEY=value lines (values must be single-line); file: the raw value of the
          single key; template: `template` with {{DOPPLER_KEY}} placeholders replaced.
        '';
      };
      keys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Doppler keys. env: all rendered; file: exactly one.";
      };
      rename = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "env format: DOPPLER_KEY = \"ENV_NAME\" (otherwise the Doppler key name is used).";
      };
      compose = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "env format: ENV_NAME = \"text with {{DOPPLER_KEY}} placeholders\" (e.g. a database URL).";
      };
      template = lib.mkOption {
        type = lib.types.nullOr lib.types.lines;
        default = null;
        description = "template format: file content with {{DOPPLER_KEY}} placeholders.";
      };
      owner = lib.mkOption { type = lib.types.str; default = "root"; };
      group = lib.mkOption { type = lib.types.str; default = "root"; };
      mode = lib.mkOption { type = lib.types.str; default = "0400"; };
      path = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = "/run/secrets/${name}";
        description = "Where the rendered secret appears.";
      };
    };
  };

  spec = pkgs.writeText "doppler-secrets-spec.json" (builtins.toJSON (lib.mapAttrs (_: s: {
    inherit (s) format keys rename compose template owner group mode;
  }) cfg.secrets));

  render = pkgs.writeText "doppler-render.jq" ''
    def need($k): if ($s[0] | has($k)) then $s[0][$k] else error("missing Doppler key: " + $k) end;
    def tpl($t):
      reduce ([$t | scan("\\{\\{([A-Za-z0-9_]+)\\}\\}") | .[0]] | unique[]) as $k
        ($t; split("{{" + $k + "}}") | join(need($k)));
    def line($k; $v):
      if ($v | test("\n")) then error("multi-line value for " + $k + " in env format")
      else $k + "=" + $v end;
    .[$n] as $c
    | if $c.format == "env" then
        ([ $c.keys[] | line(($c.rename[.] // .); need(.)) ]
         + [ $c.compose | to_entries[] | line(.key; tpl(.value)) ])
        | map(. + "\n") | join("")
      elif $c.format == "file" then need($c.keys[0])
      else tpl($c.template) end
  '';

  script = pkgs.writeShellApplication {
    name = "doppler-secrets";
    runtimeInputs = [ pkgs.doppler pkgs.jq pkgs.coreutils ];
    text = ''
      umask 077
      if [ ! -s ${cfg.tokenFile} ]; then
        echo "Doppler service token missing at ${cfg.tokenFile} (see secrets/README.md)" >&2
        exit 1
      fi
      work=$(mktemp -d /run/doppler-secrets.XXXXXX)
      trap 'rm -rf "$work"' EXIT
      DOPPLER_TOKEN=$(<${cfg.tokenFile})
      export DOPPLER_TOKEN
      # Online: fetch and refresh the encrypted fallback. Offline: read the fallback.
      doppler secrets download --no-file --format json --no-check-version \
        --project ${cfg.project} --config ${cfg.config} \
        --fallback /var/lib/doppler/fallback.json > "$work/secrets.json"
      unset DOPPLER_TOKEN
      install -d -m 0755 /run/secrets
      mapfile -t names < <(jq -r 'keys[]' ${spec})
      for name in "''${names[@]}"; do
        jq -j --slurpfile s "$work/secrets.json" --arg n "$name" -f ${render} ${spec} > "$work/out"
        owner=$(jq -r --arg n "$name" '.[$n].owner' ${spec})
        group=$(jq -r --arg n "$name" '.[$n].group' ${spec})
        mode=$(jq -r --arg n "$name" '.[$n].mode' ${spec})
        install -o "$owner" -g "$group" -m "$mode" "$work/out" "/run/secrets/$name.new"
        mv -f "/run/secrets/$name.new" "/run/secrets/$name"
      done
    '';
  };
in
{
  options.homelab.doppler = {
    project = lib.mkOption { type = lib.types.str; default = "kubernetes"; };
    config = lib.mkOption { type = lib.types.str; default = "prd"; };
    tokenFile = lib.mkOption { type = lib.types.str; default = "/etc/doppler/token"; };
    consumers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "podman-qui" ];
      description = "systemd units (without .service) that read /run/secrets: they get After= and Requires= on doppler-secrets.service.";
    };
    secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule secretType);
      default = { };
      description = "Secrets rendered to /run/secrets/<name> from Doppler.";
    };
  };

  config = {
    assertions = lib.concatLists (lib.mapAttrsToList (n: s: [
      {
        assertion = !(lib.hasInfix "/" n);
        message = "homelab.doppler.secrets.${n}: names must not contain '/'";
      }
      {
        assertion = s.format != "file" || lib.length s.keys == 1;
        message = "homelab.doppler.secrets.${n}: format \"file\" needs exactly one key";
      }
      {
        assertion = s.format != "template" || s.template != null;
        message = "homelab.doppler.secrets.${n}: format \"template\" needs `template`";
      }
    ]) cfg.secrets);

    environment.systemPackages = [ pkgs.doppler ];

    systemd.services = lib.mkMerge [
      (lib.genAttrs cfg.consumers (_: {
        after = [ "doppler-secrets.service" ];
        requires = [ "doppler-secrets.service" ];
      }))
      {
        doppler-secrets = {
          description = "Render secrets from Doppler to /run/secrets";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          wantedBy = [ "multi-user.target" ];
          environment.HOME = "/var/lib/doppler";
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            StateDirectory = "doppler";
            StateDirectoryMode = "0700";
            ExecStart = lib.getExe script;
          };
        };

        # Re-renders the files only; consumers are NOT restarted (restart them to pick up changes).
        doppler-secrets-refresh = {
          description = "Refresh Doppler secrets in /run/secrets";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" "doppler-secrets.service" ];
          environment.HOME = "/var/lib/doppler";
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "doppler";
            StateDirectoryMode = "0700";
            ExecStart = lib.getExe script;
          };
        };
      }
    ];
    systemd.timers.doppler-secrets-refresh = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "15min";
        OnUnitActiveSec = "15min";
      };
    };
  };
}
