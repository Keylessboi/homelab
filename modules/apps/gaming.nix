# Game streaming ("GeForce Now at home"): Wolf (Moonlight protocol server) as a podman
# container, streaming Steam from the server's GPU (AMD, VA-API encode) to a Moonlight client.
# Gaming ONLY: the single configured app is Steam; no desktop, browser or other apps, and
# nothing of the host is mounted into the session beyond the games dataset and its own state.
# Architecture, ports, pairing, troubleshooting: docs/gaming.md.
#
#   Wolf (host network, root, podman)  --podman.sock-->  per-session container "WolfSteam"
#      ^ Moonlight ports on LAN only                       (Steam + Proton, uid/gid of `gamer`)
#   homelab-gaming-watch: gaming mode (lower ARC, freeze background jobs) + status.json
#   homelab-game-install: put a DRM-free game in the library and register it in Steam
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.gaming;

  # Pinned by digest (multi-arch index). Bump together and re-test: Wolf's config_version and
  # the app image generation must match (docs/gaming.md, "Upgrading").
  wolfImage = "ghcr.io/games-on-whales/wolf:stable@sha256:1e90e85a0527ea399e239efc9a1331d7fd702045c8540ec8cf0c816fdf090aa8";
  steamImage = "ghcr.io/games-on-whales/steam:fedora@sha256:936e47ba0435f62070f2fa8fe35c6cfa3a5fd14953eb6994275e7e9d44ad08bc";
  pulseImage = "ghcr.io/games-on-whales/pulseaudio:fedora@sha256:ddb3af4f6cc321d02617fc9d126f855261face3e4e9fbf8f34fd3669c8c0ddeb";

  wolfPin = pkgs.writers.writePython3Bin "homelab-wolf-pin" { doCheck = false; }
    (builtins.readFile ./wolf-pin.py);

  state = "/srv/apps/wolf"; # rpool/apps/wolf -> /etc/wolf in the Wolf container
  games = "/tank/games"; # tank/games
  profileId = "moonlight-profile-id"; # the profile Moonlight clients see
  runDir = "/run/wolf"; # Wolf's API socket (host side)
  gib = n: toString (n * 1024 * 1024 * 1024);

  # podman (unlike Docker) creates the parents of the nested steamapps mounts as root inside the
  # Steam home, and Steam (uid 1500) then cannot create its own files there. The image runs
  # /etc/cont-init.d/* as root at start: hand those parents to the game user.
  homeFix = pkgs.writeShellScript "20-homelab-home.sh" ''
    mkdir -p /home/retro/.local/share/Steam
    chown 1500:1500 /home/retro/.local /home/retro/.local/share /home/retro/.local/share/Steam
  '';

  baseToml = pkgs.writeText "wolf-base.toml" (''
    hostname = "${cfg.hostname}"
    config_version = 7

    [[profiles]]
    id = "${profileId}"

    [[profiles.apps]]
    title = "Steam"
    start_virtual_compositor = true

    [profiles.apps.runner]
    type = "docker"
    name = "WolfSteam"
    image = "${steamImage}"
    mounts = [
      "${games}/steam:/home/retro/.local/share/Steam/steamapps:rw",
      "${state}/compat:/home/retro/.local/share/Steam/steamapps/compatdata:rw",
      "${state}/shadercache:/home/retro/.local/share/Steam/steamapps/shadercache:rw",
      "${games}/library:/games:rw",
      "${homeFix}:/etc/cont-init.d/20-homelab-home.sh:ro",
    ]
    env = [
      "PROTON_LOG=1",
      "RUN_SWAY=true",
      "TZ=UTC",
      "GOW_REQUIRED_DEVICES=/dev/input/* /dev/dri/*",
    ]
    devices = []
    ports = []
    base_create_json = """
    {
      "HostConfig": {
        "IpcMode": "host",
        "CapAdd": ["SYS_ADMIN", "SYS_NICE", "SYS_PTRACE", "NET_RAW", "MKNOD", "NET_ADMIN"],
        "SecurityOpt": ["seccomp=unconfined", "apparmor=unconfined"],
        "Ulimits": [{"Name":"nofile", "Hard":10240, "Soft":10240}],
        "Memory": ${gib cfg.sessionMemoryGiB},
        "CpuShares": 2048,
        "BlkioWeight": 800,
        "PidsLimit": 8192,
        "Privileged": false,
        "DeviceCgroupRules": ["c 13:* rmw", "c 244:* rmw"]
      }
    }
    """
  '' + "\n" + builtins.readFile ./gaming/wolf-gstreamer.toml);

  renderConfig = pkgs.writeShellScript "wolf-render-config" ''
    ${pkgs.python3}/bin/python3 -I ${./gaming/wolf-render-config.py} ${baseToml} ${state}/cfg/config.toml ${state} shared
    # Wolf bind-mounts <state>/<client folder>/Steam/udev into the session. Docker creates a missing
    # source, podman does not (crun: cannot stat): make sure it exists for the layouts Wolf uses
    # (empty client folder, profile_data/<profile>) and for every Steam home already there.
    for d in ${state}/Steam ${state}/profile_data/${profileId}/Steam \
             $(${pkgs.findutils}/bin/find ${state} -maxdepth 3 -type d -name Steam -not -path '*/.local/*' 2>/dev/null); do
      mkdir -p "$d/udev"
    done
  '';

  conf = pkgs.writeText "homelab-gaming.json" (builtins.toJSON {
    gamerUid = 1500;
    gamerGid = 1500;
    wolfState = state;
    gamesRoot = games;
    inherit profileId;
    wolfSocket = "${runDir}/wolf.sock";
    arcGamingBytes = cfg.arcGamingGiB * 1024 * 1024 * 1024;
    leaveGraceSeconds = 90;
    pauseServices = cfg.pauseServices;
    deprioritizeServices = cfg.deprioritizeServices;
    pauseContainers = cfg.pauseContainers;
    qbitUrl = "http://${config.vpnNamespaces.airvpn.namespaceAddress}:8080";
    # QBIT_USER/QBIT_PASS from the same sops template the reapers use (root-only, never printed)
    qbitEnvFile = config.sops.templates."reapers.env".path;
  });

  gamingTool = pkgs.writeShellScriptBin "homelab-gaming" ''
    export HOMELAB_GAMING_CONF=${conf}
    export PATH=${lib.makeBinPath [ pkgs.systemd pkgs.podman pkgs.coreutils ]}:/run/current-system/sw/bin:$PATH
    exec ${pkgs.python3}/bin/python3 -I ${./gaming/homelab-gaming.py} "$@"
  '';

  modeTool = pkgs.writeShellScriptBin "homelab-gaming-mode" ''
    case "''${1:-status}" in
      on) shift; exec ${gamingTool}/bin/homelab-gaming on "$@" ;;
      off) exec ${gamingTool}/bin/homelab-gaming off ;;
      status) exec ${gamingTool}/bin/homelab-gaming status ;;
      *) echo "usage: homelab-gaming-mode on [--hours N] | off | status" >&2; exit 2 ;;
    esac
  '';

  installTool = pkgs.writeShellScriptBin "homelab-game-install" ''
    export HOMELAB_GAMING_CONF=${conf}
    export PATH=${lib.makeBinPath [ pkgs.curl pkgs.innoextract pkgs._7zz pkgs.unzip pkgs.gnutar pkgs.gzip pkgs.xz pkgs.bzip2 pkgs.podman pkgs.coreutils ]}:$PATH
    exec ${pkgs.python3}/bin/python3 -I ${./gaming/homelab-game-install.py} "$@"
  '';

  zfsBin = "${config.boot.zfs.package}/bin/zfs";
in
{
  options.homelab.gaming = {
    hostname = lib.mkOption {
      type = lib.types.str;
      default = "awesomemediaserver";
      description = "Name shown in the Moonlight host list.";
    };
    sessionMemoryGiB = lib.mkOption {
      type = lib.types.int;
      default = 12;
      description = ''
        Hard memory limit of the Steam session container (Steam, Proton and the game). Above it
        the kernel OOM-kills inside that container only; the apps on the host are not affected.
      '';
    };
    arcGamingGiB = lib.mkOption {
      type = lib.types.int;
      default = 2;
      description = "ZFS ARC ceiling while a stream is running (restored to the boot value afterwards).";
    };
    pauseServices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "music-migration-transcode"
        "music-opus-convert"
        "homelab-storage-scan"
        "beets-import"
        "lidarr-search-sniper"
        "homelab-autofix"
        "immich-machine-learning"
      ];
      description = ''
        Heavy background jobs (names without .service/.timer): while a stream runs their timer is
        stopped, a running instance is frozen (cgroup freezer, lossless) and its CPU/IO weight is
        set to the minimum, then everything resumes. Units that do not exist are skipped. Never
        list Vaultwarden, Authentik, immich-server, Notesnook, Navidrome, Postgres or the music
        migration copy (music-migration-rsync).
      '';
    };
    deprioritizeServices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Services (names without .service) that keep running during a stream but get the lowest CPU/IO
        weight (CPUWeight=1, IOWeight=1), restored afterwards. For interactive work that must stay
        reachable (the OpenCode server); use pauseServices for batch jobs.
      '';
    };
    pauseContainers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "octo-sonic" ];
      description = "Containers paused (podman pause) during a stream, unpaused afterwards.";
    };
  };

  config = {
    environment.systemPackages = [ gamingTool modeTool installTool ];
    environment.etc."homelab-gaming.json".source = conf;

    # One unprivileged identity for everything the stream runs and installs. It is not `media`, so
    # a game cannot touch the music or photo data.
    users.groups.gamer.gid = 1500;
    users.users.gamer = {
      uid = 1500;
      group = "gamer";
      isSystemUser = true;
      home = "/var/empty";
      description = "Steam session user (Wolf)";
    };

    # --- Datasets -----------------------------------------------------------------------
    # rpool/apps/wolf is also in hosts/*/disko.nix (fresh installs); existing installs get it
    # here. tank/games is outside disko like the rest of tank. Created once, never modified.
    systemd.services.homelab-gaming-datasets = {
      description = "Create the datasets for game streaming (rpool/apps/wolf, tank/games)";
      after = [ "zfs-mount.service" "zfs-load-key-tank.service" ];
      requires = [ "zfs-load-key-tank.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ensure() { # name, then zfs create options
          local ds=$1; shift
          ${zfsBin} list -H "$ds" >/dev/null 2>&1 || ${zfsBin} create "$@" "$ds"
          ${zfsBin} mount "$ds" 2>/dev/null || true
        }
        ensure rpool/apps/wolf -o mountpoint=${state} -o recordsize=128K -o quota=80G
        # Games: large files read sequentially. zstd: the Steam client, Proton and game
        # binaries compressed 2.0x with zstd-3 in the sample measured on this host, already
        # compressed game assets cost nothing (ZFS stores them as they are), reads decompress at
        # well over the HDD speed; writes happen only at install time. atime off.
        ensure tank/games -o mountpoint=${games} -o recordsize=1M -o compression=zstd -o atime=off
        mkdir -p ${state}/cfg ${state}/compat ${state}/shadercache ${state}/profile_data \
                 ${games}/steam ${games}/library ${games}/incoming
        chown gamer:gamer ${state}/compat ${state}/shadercache ${state}/profile_data \
                          ${games} ${games}/steam ${games}/library
        chmod 0755 ${games} ${games}/steam ${games}/library ${state}
        # qBittorrent (user media) writes finished downloads here; gamer and root read them.
        chown media:gamer ${games}/incoming
        chmod 2775 ${games}/incoming
      '';
    };

    # --- Podman socket for Wolf ---------------------------------------------------------
    # Wolf creates the Steam session container through the Docker-compatible API; podman's
    # rootful socket speaks it. Wolf thereby has root-equivalent control of podman: keep it
    # to this one container (docs/gaming.md, "Security").
    systemd.sockets.podman.wantedBy = [ "sockets.target" ];

    virtualisation.oci-containers.containers.wolf = {
      image = wolfImage;
      autoStart = true;
      environment = {
        WOLF_LOG_LEVEL = "INFO";
        WOLF_RENDER_NODE = "/dev/dri/renderD128";
        WOLF_STOP_CONTAINER_ON_EXIT = "TRUE";
        WOLF_DEFAULT_RUN_UID = "1500";
        WOLF_DEFAULT_RUN_GID = "1500";
        WOLF_PULSE_IMAGE = pulseImage;
        WOLF_DOCKER_SOCKET = "/var/run/docker.sock";
      };
      volumes = [
        "${state}:/etc/wolf:rw"
        "/run/podman/podman.sock:/var/run/docker.sock:rw"
        "${runDir}:/run/user/wolf:rw"
        "/dev:/dev:rw" # Wolf creates virtual input devices; the device cgroup still limits access
        "/run/udev:/run/udev:rw"
      ];
      extraOptions = [
        "--network=host"
        "--ipc=host"
        "--device=/dev/dri"
        "--device=/dev/uinput"
        "--device=/dev/uhid"
        "--device-cgroup-rule=c 13:* rmw"
        "--security-opt=no-new-privileges"
        "--memory=2g"
        "--cpu-shares=2048"
      ];
    };

    systemd.services.podman-wolf = {
      after = [ "podman.socket" "homelab-gaming-datasets.service" "wolf-prepull.service" ];
      requires = [ "podman.socket" "homelab-gaming-datasets.service" ];
      wants = [ "wolf-prepull.service" ];
      unitConfig.RequiresMountsFor = [ state games ];
      serviceConfig = {
        RuntimeDirectory = "wolf";
        RuntimeDirectoryMode = "0750";
        RuntimeDirectoryPreserve = "yes";
        ExecStartPre = [ renderConfig ];
      };
      # Per-session containers are children of Wolf: remove them with it.
      postStop = lib.mkAfter "${pkgs.podman}/bin/podman rm -f --time 5 WolfSteam || true";
      restartTriggers = [ baseToml ];
    };

    # Pull the session images ahead of time so the first launch is not a long black screen.
    # Type=exec: starts and returns at once, so a deploy never waits for the download.
    systemd.services.wolf-prepull = {
      description = "Pre-pull the Wolf session images";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.podman ];
      serviceConfig = {
        Type = "exec";
        TimeoutStartSec = "1h";
        Restart = "on-failure";
        RestartSec = "10min";
      };
      script = ''
        podman pull ${steamImage}
        podman pull ${pulseImage}
      '';
    };

    # --- Input devices (Wolf's udev rules, 85-wolf.rules from the Wolf repo) -------------
    services.udev.extraRules = ''
      # From Wolf's 85-wolf.rules (stable): virtual pads and /dev/uinput, /dev/uhid for the input group.
      KERNEL=="uinput", SUBSYSTEM=="misc", MODE="0660", GROUP="input", OPTIONS+="static_node=uinput", TAG+="uaccess"
      KERNEL=="uhid", MODE="0660", GROUP="input", TAG+="uaccess"
      # The virtual controllers must not also drive the host's seat (Wolf issue 451).
      SUBSYSTEM=="input",  ATTR{name}=="Wolf *virtual*",  MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
      SUBSYSTEMS=="input", ATTRS{name}=="Wolf *virtual*", MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
      KERNEL=="hidraw*",   ATTRS{uevent}=="*HID_NAME=Wolf *virtual*", MODE="0660", GROUP="input", ENV{ID_SEAT}="seat9", TAG-="uaccess"
    '';


    # --- Network: LAN only ---------------------------------------------------------------
    # Moonlight/Wolf ports on the wired LAN interfaces (en*). Tailscale is a trusted interface
    # in networking.nix already. Nothing on the VPN bridge, the podman bridges or any public
    # interface (the host has none besides the LAN NIC; the router does not forward these ports).
    networking.firewall.interfaces."en*" = {
      allowedTCPPorts = [ 47984 47989 48010 ];
      allowedUDPPorts = [ 47999 48100 48200 ];
    };

    # --- Gaming mode + status ------------------------------------------------------------
    systemd.services.homelab-gaming-watch = {
      description = "Gaming mode and status for Wolf sessions";
      wantedBy = [ "multi-user.target" ];
      after = [ "podman-wolf.service" ];
      serviceConfig = {
        ExecStart = "${gamingTool}/bin/homelab-gaming watch";
        ExecStopPost = "${gamingTool}/bin/homelab-gaming leave";
        Restart = "always";
        RestartSec = 5;
        RuntimeDirectory = "homelab-gaming";
        RuntimeDirectoryMode = "0755";
        RuntimeDirectoryPreserve = "yes";
        Nice = 5;
      };
    };

    # Moonlight pairing link: Wolf only logs the one-time PIN page URL (with a secret), so a tiny
    # root helper follows its journal and the dashboard (/moonlight-pin) redirects to it.
    # /run/wolf-pin is group `wolf-pin` (defined in dashboard.nix, the dashboard's
    # SupplementaryGroups); setgid so the files inherit the group.
    systemd.tmpfiles.settings."10-wolf-pin"."/run/wolf-pin".d = {
      user = "root";
      group = "wolf-pin";
      mode = "2750";
    };
    systemd.services.homelab-wolf-pin = {
      description = "Publish Wolf's latest Moonlight pairing URL for the dashboard";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      environment.PIN_JOURNALCTL = "${config.systemd.package}/bin/journalctl";
      serviceConfig = {
        ExecStart = "${wolfPin}/bin/homelab-wolf-pin";
        Restart = "always";
        RestartSec = 5;
        Nice = 15;
        MemoryMax = "48M";
        CPUQuota = "5%";
        UMask = "0027";
        ProtectSystem = "strict";
        ReadWritePaths = [ "/run/wolf-pin" ];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelModules = true;
        ProtectClock = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        SystemCallArchitectures = "native";
      };
    };

    # Independent of the watcher: if it dies or Wolf crashes, normal mode comes back within a minute.
    systemd.services.homelab-gaming-watchdog = {
      description = "Leave gaming mode if the watcher or Wolf is gone";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${gamingTool}/bin/homelab-gaming watchdog";
      };
    };
    systemd.timers.homelab-gaming-watchdog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "1min";
        AccuracySec = "10s";
      };
    };
  };
}
