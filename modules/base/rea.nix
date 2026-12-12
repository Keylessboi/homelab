# REA ("Reverse Engineer Anything", npm `rea-agents`, MIT): a reverse-engineering toolkit with an MCP
# server and an agent skill, installed system-wide for general (non-piracy) analysis work.
#   rea-install   installs the pinned npm version into /var/lib/rea/<version> and points
#                 /var/lib/rea/current at it (oneshot, re-run when the version changes)
#   rea-register  per user (homelab.rea.users): links the skill into ~/.claude/skills, ~/.agents/skills and
#                 (if present) ~/.config/opencode/skills, registers the MCP server with Claude Code and
#                 OpenCode (idempotent; ends with HOMELAB_RESULT failed=N users=M)
# The `rea` command (environment.systemPackages) wraps the installed script with Ghidra, a JDK and the
# helper tools on PATH; the MCP server is `rea mcp` (stdio). Ghidra memory is capped (the host has little
# free RAM): GHIDRA_MAXMEM from the environment wins over homelab.rea.ghidraMaxMem.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.rea;
  root = "/var/lib/rea";
  pkgDir = "lib/node_modules/rea-agents";
  reaBin = "/run/current-system/sw/bin/rea";
  claude = "${pkgs.claude-code}/bin/claude";

  rea = pkgs.writeShellApplication {
    name = "rea";
    runtimeInputs = with pkgs; [
      nodejs_24
      procps
      jdk25
      rizin
      gdb
      apktool
      coreutils
    ];
    text = ''
      export GHIDRA_INSTALL_DIR=${pkgs.ghidra}/lib/ghidra
      export JAVA_HOME=${pkgs.jdk25}
      : "''${GHIDRA_MAXMEM:=${cfg.ghidraMaxMem}}"
      export GHIDRA_MAXMEM
      script=${root}/current/${pkgDir}/scripts/rea.mjs
      if [ ! -f "$script" ]; then
        echo "rea: not installed yet (systemctl status rea-install)" >&2
        exit 1
      fi
      exec node "$script" "$@"
    '';
  };

  install = pkgs.writeShellScript "rea-install" ''
    set -euo pipefail
    version=${lib.escapeShellArg cfg.version}
    dir=${root}/$version
    if [ ! -f "$dir/${pkgDir}/package.json" ]; then
      echo "installing rea-agents $version"
      rm -rf "$dir.tmp" "$dir"
      mkdir -p "$dir.tmp"
      npm install --global --prefix "$dir.tmp" --no-fund --no-audit "rea-agents@$version"
      mv "$dir.tmp" "$dir"
    fi
    ln -sfn "$dir" ${root}/current.tmp
    mv -T ${root}/current.tmp ${root}/current
    for old in ${root}/[0-9]*; do
      [ -e "$old" ] || continue
      case "$(basename "$old")" in
        "$version") ;;
        *) echo "removing old $old"; rm -rf "$old" ;;
      esac
    done
  '';

  # Runs as the target user: merges the REA entry into OpenCode's JSON config, keeping everything else.
  opencodeMerge = pkgs.writeShellScript "rea-opencode-merge" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.coreutils ]}
    f=$1
    entry='{"type":"local","command":["${reaBin}","mcp"],"enabled":true}'
    if [ -s "$f" ] && ${pkgs.jq}/bin/jq -e --argjson e "$entry" '.mcp.rea == $e' "$f" >/dev/null 2>&1; then
      exit 0
    fi
    tmp=$(mktemp "$(dirname "$f")/.opencode.json.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    if [ -s "$f" ]; then
      ${pkgs.jq}/bin/jq --argjson e "$entry" '.mcp = ((.mcp // {}) + {rea: $e})' "$f" >"$tmp"
      chmod --reference="$f" "$tmp"
    else
      ${pkgs.jq}/bin/jq -n --argjson e "$entry" '{mcp: {rea: $e}}' >"$tmp"
      chmod 644 "$tmp"
    fi
    mv -f "$tmp" "$f"
    trap - EXIT
  '';

  register = pkgs.writeShellScript "rea-register" ''
    set -uo pipefail
    failed=0
    total=0
    skill=${root}/current/${pkgDir}/skills/reverse-engineer-anything

    run() { # run <user> <home> cmd...
      local u=$1 h=$2
      shift 2
      if [ "$u" = root ]; then
        env HOME="$h" "$@"
      else
        ${pkgs.util-linux}/bin/runuser -u "$u" -- env HOME="$h" "$@"
      fi
    }

    link_skill() { # link_skill <user> <home> <skills dir>
      local u=$1 h=$2 d=$3
      if [ -e "$d/reverse-engineer-anything" ] && [ ! -L "$d/reverse-engineer-anything" ]; then
        echo "$u: $d/reverse-engineer-anything is a real directory; left as is" >&2
        return 0
      fi
      run "$u" "$h" ${pkgs.coreutils}/bin/mkdir -p "$d" &&
        run "$u" "$h" ${pkgs.coreutils}/bin/ln -sfn "$skill" "$d/reverse-engineer-anything"
    }

    register_user() { # register_user <user> <home>
      local u=$1 h=$2 rc=0
      if [ ! -d "$h" ]; then
        echo "$u: home $h does not exist; skipped"
        return 0
      fi
      total=$((total + 1))
      link_skill "$u" "$h" "$h/.claude/skills" || rc=1
      link_skill "$u" "$h" "$h/.agents/skills" || rc=1
      if [ -d "$h/.config/opencode" ]; then
        link_skill "$u" "$h" "$h/.config/opencode/skills" || rc=1
        if [ -e "$h/.config/opencode/opencode.jsonc" ] && [ ! -e "$h/.config/opencode/opencode.json" ]; then
          echo "$u: only opencode.jsonc exists; not merging the rea MCP entry (add it by hand)" >&2
        else
          run "$u" "$h" ${opencodeMerge} "$h/.config/opencode/opencode.json" || {
            echo "$u: opencode merge failed" >&2
            rc=1
          }
        fi
      fi
      if ! run "$u" "$h" ${claude} mcp get rea >/dev/null 2>&1; then
        run "$u" "$h" ${claude} mcp add --scope user rea -- ${reaBin} mcp || {
          echo "$u: claude mcp add failed" >&2
          rc=1
        }
      fi
      if [ "$rc" -ne 0 ]; then
        failed=$((failed + 1))
      else
        echo "$u: registered"
      fi
    }

    ${lib.concatMapStringsSep "\n" (
      u: "register_user ${lib.escapeShellArg u} ${lib.escapeShellArg config.users.users.${u}.home}"
    ) cfg.users}

    echo "HOMELAB_RESULT failed=$failed users=$total"
    [ "$failed" -eq 0 ]
  '';
in
{
  options.homelab.rea = {
    enable = lib.mkEnableOption "REA (Reverse Engineer Anything) toolkit, MCP server and skill" // {
      default = true;
    };
    version = lib.mkOption {
      type = lib.types.str;
      default = "7.1.0";
      description = "Pinned rea-agents npm version.";
    };
    users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "travis"
        "root"
      ]
      ++ lib.optional config.homelab.devenv.enable config.homelab.devenv.user;
      description = "Users whose agents get the REA skill and MCP server registered.";
    };
    ghidraMaxMem = lib.mkOption {
      type = lib.types.str;
      default = "2G";
      description = "Default GHIDRA_MAXMEM (used only when not already set in the environment).";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ rea ];

    systemd.services.rea-install = {
      description = "Install REA (rea-agents ${cfg.version})";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = with pkgs; [
        nodejs_24
        coreutils
        git
      ];
      environment = {
        HOME = "${root}/npm-home";
        npm_config_cache = "${root}/npm-cache";
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "15min";
        User = "root";
        StateDirectory = "rea";
        StateDirectoryMode = "0755";
        ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${root}/npm-home ${root}/npm-cache";
        ExecStart = install;
      };
    };

    systemd.services.rea-register = {
      description = "Register the REA skill and MCP server for agent users";
      wantedBy = [ "multi-user.target" ];
      after = [ "rea-install.service" ];
      requires = [ "rea-install.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "root";
        ExecStart = register;
      };
    };
  };
}
