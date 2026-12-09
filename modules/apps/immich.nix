# Immich via the native NixOS module (nixos-26.11 ships immich 3.4.2, newer than the
# source deployment's v3.3.6, so no container fallback is needed). The module also
# provisions redis, the `immich` database/user (peer auth over the unix socket) and
# the vectorchord/pgvector extensions in the shared PostgreSQL (postgres.nix).
{ config, lib, pkgs, ... }:
let
  domain = config.homelab.apps.domain;
in
{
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
  systemd.services.immich-server.unitConfig.RequiresMountsFor = [ "/tank/apps/immich" ];

  services.caddy.virtualHosts."immich.${domain}".extraConfig = ''
    tls internal
    reverse_proxy 127.0.0.1:${toString config.services.immich.port}
  '';
}
