# Immich via the native NixOS module (nixos-26.11 ships immich 3.4.2, newer than the
# source deployment's v3.3.6, so no container fallback is needed). The module also
# provisions redis, the `immich` database/user (peer auth over the unix socket) and
# the vectorchord/pgvector extensions in the shared PostgreSQL (postgres.nix).
#
# Storage tiering: mediaLocation stays on tank (originals in library/, upload/, profile/,
# backups/). Immich expects thumbs/ and encoded-video/ as direct children of mediaLocation
# (each with a `.immich` marker that its startup integrity check looks for), so the two
# small, random-read directories are bind-mounted from the NVMe dataset
# rpool/apps/immich-cache into immich-server's mount namespace. Only immich-server touches
# these folders (microservices are merged into it). See docs/storage.md.
{ config, lib, pkgs, ... }:
let
  domain = config.homelab.apps.domain;
in
{
  # nixos-26.11 (2026-12-08): python3.14-openexr (needed by immich-ml via pillow-jxl-plugin)
  # fails its build-dependency version check (build 1.5.1 < 1.6.1, scikit-build-core 1.0.2 <
  # 1.1.1). The build works with the older tools; skip the check. Drop once nixpkgs fixes it.
  nixpkgs.overlays = [
    (final: prev: {
      pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
        (pyFinal: pyPrev: {
          openexr = pyPrev.openexr.overridePythonAttrs (old: {
            pypaBuildFlags = (old.pypaBuildFlags or [ ]) ++ [ "--skip-dependency-check" ];
          });
        })
      ];
    })
  ];

  services.immich = {
    enable = true;
    host = "127.0.0.1";
    port = 2283;
    mediaLocation = "/tank/apps/immich/library";
    # Declarative config (IMMICH_CONFIG_FILE=/run/immich/config.json). While `settings` is
    # non-null the admin UI shows these values read-only; unlisted keys keep Immich's defaults.
    # The DB held only defaults when this was set (audit 2026-12-10), so nothing was overridden.
    settings = {
      ffmpeg = {
        # "smaller transcodes" (owner decision 2026-12-10): 720p, h264 (plays everywhere), CRF 28,
        # VA-API on the RX 5500 (radeonsi). Policy stays "required": only files the browser
        # cannot play natively are transcoded; "optimal" would also shrink every >720p h264 video.
        transcode = "required";
        targetResolution = "720";
        targetVideoCodec = "h264";
        crf = 28;
        preset = "medium";
        accel = "vaapi";
        # Hardware encode only, on purpose (measured 2026-12-10 on this box, docs/gpu.md): VA-API decode
        # works and cuts CPU time ~10-20x, but Immich's hw-decode command (-noautorotate + scale_vaapi)
        # writes NO rotation flag into the output with this ffmpeg, so portrait phone videos (58 of a
        # sample of 100) would come out sideways. No error occurs, so Immich's fallback to software decode
        # (it does retry on failure) never triggers. Re-test when Immich or jellyfin-ffmpeg is bumped.
        accelDecode = false;
        preferredHwDevice = "/dev/dri/renderD128";
      };
      # Sign in with Authentik, as on the old cluster (its immich.json; the cutover had not
      # carried it over). The client secret comes from the migrated config JSON in sops.
      oauth = {
        enabled = true;
        issuerUrl = "https://authentik.${config.homelab.apps.domain}/application/o/immich/";
        clientId = "immich-oidc";
        clientSecret._secret = "/run/immich-oauth/client-secret";
        scope = "openid email profile";
        signingAlgorithm = "RS256";
        profileSigningAlgorithm = "none";
        storageLabelClaim = "preferred_username";
        storageQuotaClaim = "immich_quota";
        roleClaim = "immich_role";
        defaultStorageQuota = 0;
        buttonText = "Sign in with Authentik";
        autoRegister = true;
        autoLaunch = false;
        mobileOverrideEnabled = true;
        mobileRedirectUri = "https://immich.${config.homelab.apps.domain}/api/oauth/mobile-redirect";
        timeout = 30000;
      };
      # Also from the old immich.json.
      integrityChecks = {
        missingFiles = { enabled = true; cronExpression = "0 03 * * 0"; };
        untrackedFiles = { enabled = true; cronExpression = "0 03 * * 0"; };
        checksumFiles = { enabled = true; cronExpression = "0 03 * * *"; timeLimit = 3600000; percentageLimit = 1; };
      };
    };
    machine-learning.enable = true;
    # Grants immich-server the render node (the unit otherwise has PrivateDevices); also shared
    # with the gaming module's Wolf container, which only needs read-write on the same node.
    accelerationDevices = [ "/dev/dri/renderD128" ];
  };
  # Gaming mode only lowers its CPU/IO weight and never freezes it: gunicorn kills a worker whose heartbeat
  # stops for longer than its timeout, so every thaw gave WORKER TIMEOUT + SIGKILL + a python core dump
  # (D-20261215-3). The list merges with the other modules' entries.
  homelab.gaming.deprioritizeServices = [ "immich-machine-learning" ];
  users.users.${config.services.immich.user}.extraGroups = [ "render" "video" ];

  # OAuth client secret: extracted from the migrated immich.json (sops) into a root-only file
  # that immich-server's config renderer loads via LoadCredential.
  sops.secrets."immich-config/IMMICH_CONFIG_JSON" = { };
  # Admin API key (root-only file under /run/secrets/immich-api): lets scripts/smoke-test.sh run its
  # asset/original/thumbnail checks through the API instead of falling back to the database.
  sops.secrets."immich-api/IMMICH_API_KEY" = { };
  systemd.services.immich-oauth-secret = {
    description = "Extract Immich's OAuth client secret from the migrated config";
    before = [ "immich-server.service" ];
    requiredBy = [ "immich-server.service" ];
    after = [ "sops-install-secrets.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      RuntimeDirectory = "immich-oauth";
      RuntimeDirectoryMode = "0700";
      RuntimeDirectoryPreserve = true;
      UMask = "0077";
    };
    script = ''
      ${pkgs.jq}/bin/jq -je '.oauth.clientSecret' ${config.sops.secrets."immich-config/IMMICH_CONFIG_JSON".path} \
        > /run/immich-oauth/client-secret
    '';
  };

  # The module only fixes mode on an existing mediaLocation; make sure it exists.
  systemd.tmpfiles.settings."10-immich-data"."/tank/apps/immich/library".d = {
    user = config.services.immich.user;
    group = config.services.immich.group;
    mode = "0700";
  };

  # Mount points on tank (empty directories under the bind) and the NVMe backing dirs.
  systemd.tmpfiles.settings."10-immich-cache" = {
    "/tank/apps/immich/library/thumbs".d = {
      user = config.services.immich.user;
      group = config.services.immich.group;
      mode = "0700";
    };
    "/tank/apps/immich/library/encoded-video".d = {
      user = config.services.immich.user;
      group = config.services.immich.group;
      mode = "0700";
    };
    # Visible on the host only (immich-server sees the NVMe bind mount over it): says where the files are.
    "/tank/apps/immich/library/encoded-video/WHERE-ARE-THE-FILES.txt".f = {
      mode = "0444";
      argument = "Transcoded videos and thumbnails live on NVMe in /srv/apps/immich-cache/{encoded-video,thumbs}. They are bind-mounted here only inside immich-server's mount namespace, so this directory looks empty from the host. See docs/storage.md.";
    };
    "/tank/apps/immich/library/thumbs/WHERE-ARE-THE-FILES.txt".f = {
      mode = "0444";
      argument = "Transcoded videos and thumbnails live on NVMe in /srv/apps/immich-cache/{encoded-video,thumbs}. They are bind-mounted here only inside immich-server's mount namespace, so this directory looks empty from the host. See docs/storage.md.";
    };
    "/srv/apps/immich-cache".d = {
      user = config.services.immich.user;
      group = config.services.immich.group;
      mode = "0700";
    };
    "/srv/apps/immich-cache/thumbs".d = {
      user = config.services.immich.user;
      group = config.services.immich.group;
      mode = "0700";
    };
    "/srv/apps/immich-cache/encoded-video".d = {
      user = config.services.immich.user;
      group = config.services.immich.group;
      mode = "0700";
    };
  };

  systemd.services.immich-server = {
    unitConfig.RequiresMountsFor = [ "/tank/apps/immich" "/srv/apps/immich-cache" ];
    serviceConfig.BindPaths = [
      "/srv/apps/immich-cache/thumbs:${config.services.immich.mediaLocation}/thumbs"
      "/srv/apps/immich-cache/encoded-video:${config.services.immich.mediaLocation}/encoded-video"
    ];
  };

  services.caddy.virtualHosts."immich.${domain}".extraConfig = ''
    reverse_proxy 127.0.0.1:${toString config.services.immich.port}
  '';
}
