# The on-server agent is replaceable (docs/agent.md). Every job that needs an AI agent (the log
# watcher's auto-fix today, anything later) calls ONE wrapper, `homelab-agent-run`, never `claude`
# directly:
#
#   homelab-agent-run --prompt-file F --cwd D [--no-push] [--max-minutes N] [--model M]
#
# backend = "claude": `claude -p --permission-mode auto ...` with a budget cap (the behaviour before this
#                     module existed); stream-json on stdout.
# backend = "custom": any other headless CLI (for example the owner's deepseek-godmode): the command, an
#                     argument template, how the prompt is handed over, extra environment and an env file
#                     rendered from a sops secret that the owner adds (this module never creates secrets).
# The Claude-specific Remote Control service (claude-remote.nix) is independent of this switch.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.agent;
  c = cfg.custom;
  home = config.users.users.${cfg.user}.home;
  hasSecret = cfg.backend == "custom" && c.apiKeySecret != null && config.sops.secrets ? ${c.apiKeySecret};
  envFile = config.sops.templates."homelab-agent.env".path;

  wrapper = pkgs.writeShellScriptBin "homelab-agent-run" ''
    set -euo pipefail
    export HOME=''${HOME:-${home}}
    export PATH=/run/wrappers/bin:${lib.makeBinPath [ pkgs.coreutils pkgs.git pkgs.openssh ]}:/etc/profiles/per-user/${cfg.user}/bin:/run/current-system/sw/bin:$PATH
    backend=${cfg.backend}
    prompt="" cwd="" nopush=0 maxmin=20 model=${lib.escapeShellArg cfg.claude.model} budget=${lib.escapeShellArg cfg.claude.maxBudgetUsd}
    usage() { echo "usage: homelab-agent-run --prompt-file F --cwd D [--no-push] [--max-minutes N] [--model M]" >&2; exit 2; }
    while [ $# -gt 0 ]; do
      case "$1" in
        --prompt-file) prompt=$2; shift 2 ;;
        --cwd) cwd=$2; shift 2 ;;
        --no-push) nopush=1; shift ;;
        --max-minutes) maxmin=$2; shift 2 ;;
        --model) model=$2; shift 2 ;;
        --backend) backend=$2; shift 2 ;;   # test/override: claude | custom
        --max-budget-usd) budget=$2; shift 2 ;;
        *) usage ;;
      esac
    done
    [ -r "$prompt" ] && [ -d "$cwd" ] || usage
    cd "$cwd"
    # Everything a backend may want to know, whatever its own flags look like.
    export AGENT_PROMPT_FILE=$prompt AGENT_CWD=$cwd AGENT_NO_PUSH=$nopush AGENT_MAX_MINUTES=$maxmin AGENT_MODEL=$model

    case "$backend" in
      claude)
        args=(-p --permission-mode auto --permission-prompts none --output-format stream-json --verbose
              --model "$model" --max-budget-usd "$budget")
        # Test runs: the prompt says "do not push" and the tool is denied as well.
        [ "$nopush" = 1 ] && args+=(--disallowedTools "Bash(git push:*)" "Bash(git * push*)")
        exec timeout --kill-after=30 "''${maxmin}m" ${lib.escapeShellArg cfg.claude.command} "''${args[@]}" < "$prompt"
        ;;
      custom)
        ${lib.optionalString hasSecret ''
          set -a; . ${envFile}; set +a
        ''}
        ${lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}") c.environment)}
        tmpl=(${lib.escapeShellArgs c.args})
        args=()
        ptext=""
        ${lib.optionalString (c.promptVia == "arg") ''ptext=$(cat "$prompt")''}
        for a in "''${tmpl[@]}"; do
          a=''${a//\{prompt_file\}/$prompt}; a=''${a//\{cwd\}/$cwd}; a=''${a//\{max_minutes\}/$maxmin}
          a=''${a//\{model\}/$model}; a=''${a//\{no_push\}/$nopush}; a=''${a//\{prompt\}/$ptext}
          args+=("$a")
        done
        ${if c.promptVia == "stdin" then ''
          exec timeout --kill-after=30 "''${maxmin}m" ${lib.escapeShellArg c.command} "''${args[@]}" < "$prompt"
        '' else ''
          exec timeout --kill-after=30 "''${maxmin}m" ${lib.escapeShellArg c.command} "''${args[@]}" < /dev/null
        ''}
        ;;
      *) echo "unknown backend $backend" >&2; exit 2 ;;
    esac
  '';
in
{
  imports = [
    (lib.mkRenamedOptionModule [ "homelab" "logWatcher" "autofix" "model" ] [ "homelab" "agent" "claude" "model" ])
    (lib.mkRenamedOptionModule [ "homelab" "logWatcher" "autofix" "maxBudgetUsd" ] [ "homelab" "agent" "claude" "maxBudgetUsd" ])
  ];

  options.homelab.agent = {
    backend = lib.mkOption {
      type = lib.types.enum [ "claude" "custom" ];
      default = "claude";
      description = "Which agent CLI `homelab-agent-run` starts.";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = config.homelab.gitops.user;
      description = "User the agent jobs run as (it needs sudo, the clone and the deploy key).";
    };
    claude = {
      command = lib.mkOption { type = lib.types.str; default = "${pkgs.claude-code}/bin/claude"; };
      model = lib.mkOption { type = lib.types.str; default = "opus"; description = "claude --model alias."; };
      maxBudgetUsd = lib.mkOption { type = lib.types.str; default = "5"; description = "claude --max-budget-usd per run."; };
    };
    package = lib.mkOption { type = lib.types.package; default = wrapper; readOnly = true; internal = true; };
    custom = {
      command = lib.mkOption { type = lib.types.str; default = ""; example = "/home/travis/bin/deepseek-godmode"; description = "Executable of the custom agent."; };
      args = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "run" "--prompt-file" "{prompt_file}" "--workdir" "{cwd}" "--max-minutes" "{max_minutes}" ];
        description = ''
          One-shot headless argument template. Placeholders: {prompt_file}, {prompt} (the text),
          {cwd}, {max_minutes}, {model}, {no_push} (0 or 1). The same values are exported as
          AGENT_PROMPT_FILE, AGENT_CWD, AGENT_MAX_MINUTES, AGENT_MODEL, AGENT_NO_PUSH.
        '';
      };
      promptVia = lib.mkOption {
        type = lib.types.enum [ "stdin" "file" "arg" ];
        default = "stdin";
        description = "stdin: the prompt file is the command's stdin; file/arg: via {prompt_file} / {prompt} in args.";
      };
      environment = lib.mkOption { type = lib.types.attrsOf lib.types.str; default = { }; description = "Extra (non-secret) environment."; };
      apiKeySecret = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "agent/API_KEY";
        description = ''
          Name of a sops secret (group/KEY in secrets.yaml, added by the owner with `sops`; this module
          never creates it). When it is declared as a sops secret it is rendered to an env file
          (owned by the agent user, mode 0400) that the wrapper sources: `<apiKeyEnvVar>=<value>`.
        '';
      };
      apiKeyEnvVar = lib.mkOption { type = lib.types.str; default = "AGENT_API_KEY"; };
    };
  };

  config = lib.mkMerge [
    {
      environment.systemPackages = [ wrapper ];
      assertions = [{
        assertion = cfg.backend != "custom" || c.command != "";
        message = "homelab.agent.backend = \"custom\" needs homelab.agent.custom.command";
      }];
    }
    (lib.mkIf hasSecret {
      sops.templates."homelab-agent.env" = {
        owner = cfg.user;
        mode = "0400";
        content = ''
          ${c.apiKeyEnvVar}=${config.sops.placeholder.${c.apiKeySecret}}
        '';
      };
    })
  ];
}
