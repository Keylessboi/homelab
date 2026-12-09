# qui v1.30.0 (qBittorrent web UI) from namespace downloads, ghcr.io/autobrr/qui:v1.30.0.
# Config/DB: /tank/apps/qui (the old qui-config volume) so users, OIDC settings and the
# stored qBittorrent instance carry over. The qBittorrent URL stored in qui
# (http://qbittorrent.downloads.svc.cluster.local:8080) keeps working through an --add-host
# entry that points at the VPN namespace address. qui does its own OIDC login against Authentik
# (QUI__OIDC_*) and the site is additionally behind Authentik forward auth, as in the cluster.
{ config, lib, ... }:
let
  l = import ../lib.nix { inherit lib; };
  domain = config.homelab.apps.domain;
  nsAddr = config.vpnNamespaces.airvpn.namespaceAddress;
in
{
  # Expected variables (names only): QUI__OIDC_CLIENT_ID, QUI__OIDC_CLIENT_SECRET.
  sops.secrets."qui/env" = { owner = "root"; mode = "0400"; };

  virtualisation.oci-containers.containers.qui = {
    image = "ghcr.io/autobrr/qui:v1.30.0";
    autoStart = true;
    user = "1000:1001";
    environment = {
      QUI__HOST = "0.0.0.0";
      QUI__PORT = "7476";
      QUI__DATA_DIR = "/config";
      QUI__BASE_URL = "/";
      TZ = "UTC";
      QUI__OIDC_ENABLED = "true";
      QUI__OIDC_ISSUER = "https://authentik.${domain}/application/o/qui-oidc/";
      QUI__OIDC_REDIRECT_URL = "https://qui.${domain}/api/auth/oidc/callback";
    };
    environmentFiles = [ config.sops.secrets."qui/env".path ];
    volumes = [ "/tank/apps/qui:/config" ];
    ports = [ "127.0.0.1:7476:7476" ];
    extraOptions = [
      "--network=${l.netName}"
      # OIDC discovery against the public name without leaving the host.
      "--add-host=authentik.${domain}:${l.hostAddr}"
    ] ++ l.compatHosts nsAddr;
  };

  systemd.services.podman-qui = {
    after = [ "podman-network-${l.netName}.service" ];
    requires = [ "podman-network-${l.netName}.service" ];
    unitConfig.RequiresMountsFor = [ "/tank/apps/qui" ];
  };

  systemd.tmpfiles.settings."10-qui"."/tank/apps/qui".d = {
    user = "media";
    group = "media";
    mode = "0750";
  };

  services.caddy.virtualHosts."qui.${domain}".extraConfig = l.protectedSite {
    upstream = "127.0.0.1:7476";
  };
}
