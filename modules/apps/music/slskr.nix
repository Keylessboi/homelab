# slskr (Rust, slskd-compatible Soulseek daemon) as a PARALLEL, DISABLED-BY-DEFAULT trial next to
# slskd. Decision 2026-12-12: slskd is to be replaced by slskr; this is step 1 (trial). See docs/slskr.md.
#
# - Pinned release binary (static musl build, sha256 from the release's SHA256SUMS.txt), no build.
# - Runs in the `airvpn` namespace exactly like slskd (vpnConfinement), never outside it.
# - Own web/API port (5041, slskd keeps 5030; 5031 is slskr's default HTTPS port) and own Soulseek port (6875, slskd keeps 6874).
# - Auth ON; API key + web password are self-provisioned (generateTrialSecrets, slskr-trial-secrets unit);
#   Soulseek login: none in phase A (soulseekLogin = false, no contact); phase B needs an owner-made account.
# - No shares, DHT/mesh/QUIC/overlay/pods/Spotify/webhooks/telemetry/version check off, no Caddy vhost,
#   no firewall ports, downloads into /srv/scratch/slskr-trial (not backed up, never imported by the
#   reapers/beets). State goes to StateDirectory (/var/lib/slskr on rpool/var): NO new ZFS dataset.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.music.slskr;
  l = import ../lib.nix { inherit lib; };
  nsAddr = config.vpnNamespaces.airvpn.namespaceAddress;
  toml = pkgs.formats.toml { };

  slskr = pkgs.stdenvNoCC.mkDerivation {
    pname = "slskr";
    inherit (cfg) version;
    src = pkgs.fetchurl {
      url = "https://github.com/snapetech-org/slskr/releases/download/v${cfg.version}/slskr-v${cfg.version}-x86_64-unknown-linux-musl.tar.gz";
      hash = cfg.hash;
    };
    # Static binary: nothing to patch. The web UI is expected at ./web/build relative to the
    # working directory (RUN.txt in the archive), so keep both under share/slskr.
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      runHook preInstall
      mkdir -p $out/bin $out/share/slskr
      install -m755 slskr $out/bin/slskr
      cp -r web $out/share/slskr/web
      runHook postInstall
    '';
    meta = {
      description = "slskr, a Rust Soulseek daemon with an slskd-compatible API";
      license = lib.licenses.agpl3Only;
      platforms = [ "x86_64-linux" ];
      mainProgram = "slskr";
    };
  };
  # Exposed for `nix build` checks: homelab.music.slskr.package.
  pkg = slskr;

  stateDir = "/var/lib/slskr";
  trialDir = "/var/lib/homelab-trials/slskr";
  gen = cfg.generateTrialSecrets;
  login = cfg.soulseekLogin;
  dlDir = "/srv/scratch/slskr-trial";

  settings = {
    flags = {
      no_version_check = true; # no update check call-home
      no_share_scan = true;
    };
    app = {
      http_bind = "${nsAddr}:${toString cfg.webPort}"; # namespace address, reached by the host via DNAT
      state_dir = stateDir;
      auto_connect = cfg.soulseekLogin; # false: never contacts the Soulseek server (phase A)
      log_level = "info";
    };
    network = {
      listen_port = cfg.listenPort;
      credential_store = "systemd"; # reads $CREDENTIALS_DIRECTORY/slsk-username and slsk-password
    };
    listeners = {
      regular_bind = "0.0.0.0:${toString cfg.listenPort}";
      advertised_port = cfg.listenPort;
    };
    # Everything beyond plain Soulseek is off.
    dht.enabled = false;
    mesh = {
      enabled = false;
      enable_overlay = false;
      enable_dht = false;
      enable_stun = false;
    };
    overlay = { enable = false; enable_quic = false; };
    podcore.gold_star_club.autojoin = false;
    feature.swagger = false;
    metrics.enabled = false;
    persistence.enabled = false;
    compatibility = { profile = "native"; remote_configuration = false; debug = false; };
    integrations = {
      spotify.enabled = false;
      lidarr.enabled = false;
      bridge.enabled = false;
      external_visualizer.launch_enabled = false;
    };
    telemetry.tracing.enabled = false;
    shares = {
      dirs = cfg.shareDirs;
      follow_symlinks = false;
      include_hidden = false;
    };
    auth = {
      disabled = false;
      cookie_auth_enabled = false;
      trusted_proxy_cidrs = [ "127.0.0.1/32" ];
    };
  };
  configFile = toml.generate "slskr.toml" settings;

  # Secrets stay out of the store and the unit: systemd credentials, assembled into env at start.
  start = pkgs.writeShellScript "slskr-start" ''
    set -eu
    rd() { ${pkgs.coreutils}/bin/tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/$1"; }
    key=$(rd api-key)
    export SLSKR_API_TOKEN="$key"
    export SLSKD_API_KEYS_JSON=$(${pkgs.jq}/bin/jq -cn --arg k "$key" --arg c "${cfg.apiKeyCidr}" \
      '{trial: {key: $k, role: "readwrite", cidr: $c}}')
    export SLSKD_USERNAME=${lib.escapeShellArg cfg.webUsername}
    SLSKD_PASSWORD=$(rd web-password); export SLSKD_PASSWORD
    exec ${pkg}/bin/slskr serve
  '';
in
{
  options.homelab.music.slskr = {
    enable = lib.mkEnableOption "the slskr trial (parallel to slskd, inside the airvpn namespace)";
    version = lib.mkOption {
      type = lib.types.str;
      default = "0.2.108";
      description = "Pinned slskr release; change `hash` with it (sha256 of the musl tarball from the release's SHA256SUMS.txt, SRI form).";
    };
    hash = lib.mkOption {
      type = lib.types.str;
      default = "sha256-+SrzTfrVPvZw8TIE5uZ5OA1/RTztZJostr+LC8ddH4g=";
      description = "SRI sha256 of slskr-v<version>-x86_64-unknown-linux-musl.tar.gz.";
    };
    package = lib.mkOption { type = lib.types.package; readOnly = true; default = pkg; };
    webPort = lib.mkOption { type = lib.types.port; default = 5041; description = "Web UI / API port inside the namespace (slskd uses 5030; 5031 is slskr's own default HTTPS port, so avoid it)."; };
    listenPort = lib.mkOption { type = lib.types.port; default = 6875; description = "Soulseek peer port inside the namespace (slskd uses 6874). Only 6874 is forwarded at AirVPN (openVPNPorts in vpn.nix), so peers reach slskr only with listenPort = 6874, which needs homelab.music.slskd.enable = false."; };
    webUsername = lib.mkOption { type = lib.types.str; default = "slskr"; };
    apiKeyCidr = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1/32,${l.subnet},192.168.15.0/24";
      description = "Source CIDRs allowed for the API key: loopback, the podman network (cellarr, octo), the namespace/host veth.";
    };
    shareDirs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Shared directories. Must stay empty while homelab.music.migration.active (same rule as slskd).";
    };
    generateTrialSecrets = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Self-provision the API key and web password (random, root-only files under /var/lib/homelab-trials/slskr, created once by slskr-trial-secrets) as the defaults of apiKeyFile/webPasswordFile. Never generates a Soulseek account.";
    };
    soulseekLogin = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Connect to the Soulseek server. false = phase A, API-shape testing only, no Soulseek contact (no credentials are given to slskr, auto_connect and reconnect off). true needs an account the OWNER created by hand (soulseekUsernameFile/soulseekPasswordFile); generated usernames are against the Soulseek server rules.";
    };
    apiKeyFile = lib.mkOption { type = lib.types.nullOr lib.types.path; default = if gen then "${trialDir}/api_key" else null; defaultText = lib.literalExpression "generated file when generateTrialSecrets"; description = "File with the API key (16-255 chars), e.g. /run/secrets/slskr/API_KEY after the owner adds the sops key."; };
    soulseekUsernameFile = lib.mkOption { type = lib.types.nullOr lib.types.path; default = null; description = "File with the login of an account the owner created by hand (only used when soulseekLogin = true; not the slskd login)."; };
    soulseekPasswordFile = lib.mkOption { type = lib.types.nullOr lib.types.path; default = null; };
    webPasswordFile = lib.mkOption { type = lib.types.nullOr lib.types.path; default = if gen then "${trialDir}/web_password" else null; defaultText = lib.literalExpression "generated file when generateTrialSecrets"; description = "File with the web UI / session password (Octo logs in with it)."; };
    memoryMax = lib.mkOption { type = lib.types.str; default = "512M"; };
    cpuQuota = lib.mkOption { type = lib.types.str; default = "50%"; };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.apiKeyFile != null && cfg.webPasswordFile != null;
        message = "homelab.music.slskr: set apiKeyFile and webPasswordFile, or leave generateTrialSecrets = true. See docs/slskr.md.";
      }
      {
        assertion = !login || (cfg.soulseekUsernameFile != null && cfg.soulseekPasswordFile != null);
        message = "homelab.music.slskr: soulseekLogin = true needs soulseekUsernameFile and soulseekPasswordFile of a Soulseek account the OWNER created by hand. Do not generate usernames: the Soulseek server rules forbid automated/random account creation (https://www.slsknet.org/news/node/681). See docs/slskr.md.";
      }
      {
        assertion = !(config.homelab.music.migration.active && cfg.shareDirs != [ ]);
        message = "homelab.music.slskr: no shares while homelab.music.migration.active (same as slskd, docs/music-cutover.md).";
      }
    ];

    users.users.slskr = { isSystemUser = true; group = "slskr"; };
    users.groups.slskr = { };

    # Self-provisioned phase-A secrets: random, root-only, created once, never logged or in the store.
    systemd.services.slskr-trial-secrets = lib.mkIf gen {
      description = "Create the slskr trial API key and web password (once)";
      before = [ "slskr.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "root";
        UMask = "0077";
      };
      path = [ pkgs.coreutils ];
      script = ''
        set -eu
        umask 077
        install -d -m 0700 -o root -g root /var/lib/homelab-trials ${trialDir}
        cd ${trialDir}
        if [ ! -s api_key ]; then head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > api_key.tmp && mv api_key.tmp api_key; fi
        if [ ! -s web_password ]; then head -c 64 /dev/urandom | base32 | tr -d '=\n' | head -c 24 > web_password.tmp && mv web_password.tmp web_password; fi
        chmod 0600 api_key web_password
      '';
    };

    systemd.services.slskr = {
      description = "slskr (Soulseek, slskd-compatible trial) inside the airvpn namespace";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ] ++ lib.optional gen "slskr-trial-secrets.service";
      requires = lib.optional gen "slskr-trial-secrets.service";
      vpnConfinement = {
        enable = true;
        vpnNamespace = "airvpn";
      };
      environment = {
        SLSKR_CONFIG = "${configFile}";
        SLSKR_STATE_DIR = stateDir;
        SLSKR_DOWNLOADS_DIR = "${dlDir}/complete";
        SLSKR_INCOMPLETE_DIR = "${dlDir}/incomplete";
        SLSKR_AUTH_DISABLED = "false";
        SLSKR_AUTO_CONNECT = if login then "true" else "false";
        SLSKR_RECONNECT = if login then "true" else "false";
        SLSKR_DHT_ENABLED = "false";
        SLSKD_NO_VERSION_CHECK = "true";
        # slskd's default HTTPS listener (0.0.0.0:5031) is inherited by slskr's slskd-compat layer and
        # collides with our HTTP bind on 5031 ("failed to bind 0.0.0.0:5031", D-20261213-3). No HTTPS here.
        SLSKD_NO_HTTPS = "true";
      };
      unitConfig.RequiresMountsFor = [ "/srv/scratch" ];
      serviceConfig = {
        ExecStart = start;
        WorkingDirectory = "${pkg}/share/slskr";
        User = "slskr";
        Group = "slskr";
        StateDirectory = "slskr";
        StateDirectoryMode = "0700";
        # Phase A (soulseekLogin = false): no slsk-* credentials at all. slskr's systemd credential store
        # returns "none configured" when both files are absent (credential_store.rs load_systemd): no placeholder.
        LoadCredential = [
          "api-key:${toString cfg.apiKeyFile}"
          "web-password:${toString cfg.webPasswordFile}"
        ] ++ lib.optionals login [
          "slsk-username:${toString cfg.soulseekUsernameFile}"
          "slsk-password:${toString cfg.soulseekPasswordFile}"
        ];
        Restart = "on-failure";
        RestartSec = "10s";
        MemoryMax = cfg.memoryMax;
        CPUQuota = cfg.cpuQuota;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        ReadWritePaths = [ dlDir ];
      };
    };

    systemd.tmpfiles.settings."10-slskr" = {
      "${dlDir}".d = { user = "slskr"; group = "slskr"; mode = "0750"; };
      "${dlDir}/complete".d = { user = "slskr"; group = "slskr"; mode = "0750"; };
      "${dlDir}/incomplete".d = { user = "slskr"; group = "slskr"; mode = "0750"; };
    };

    # Same exposure as slskd's 5030: host and podman network via DNAT to the namespace, LAN dropped.
    vpnNamespaces.airvpn.portMappings = [ { from = cfg.webPort; to = cfg.webPort; } ];
    networking.nftables.tables.vpn-ui-guard-slskr = {
      family = "inet";
      content = ''
        chain forward {
          type filter hook forward priority filter - 1; policy accept;
          ip daddr ${nsAddr} tcp dport ${toString cfg.webPort} ip saddr != ${l.subnet} drop
          ip6 daddr fd93:9701:1d00::2 tcp dport ${toString cfg.webPort} drop
        }
      '';
    };
  };
}
