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
    # null = configure in the web UI (settings live in the DB, like the source).
    settings = null;
    machine-learning.enable = true;
    # VAAPI later: accelerationDevices = [ "/dev/dri/renderD128" ];
    # then add the immich user to the "render"/"video" groups.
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
