# qui v1.30.0 (qBittorrent web UI) from namespace downloads, ghcr.io/autobrr/qui:v1.30.0.
# Config/DB: /srv/apps/qui (the old qui-config volume) so users, OIDC settings and the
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
  # Group qui-oidc: QUI_OIDC_CLIENT_ID, QUI_OIDC_CLIENT_SECRET.
  sops.secrets = lib.genAttrs [
    "qui-oidc/QUI_OIDC_CLIENT_ID" "qui-oidc/QUI_OIDC_CLIENT_SECRET"
  ] (_: { });
  sops.templates."qui.env" = {
    restartUnits = [ "podman-qui.service" ];
    content = ''
      QUI__OIDC_CLIENT_ID=${config.sops.placeholder."qui-oidc/QUI_OIDC_CLIENT_ID"}
      QUI__OIDC_CLIENT_SECRET=${config.sops.placeholder."qui-oidc/QUI_OIDC_CLIENT_SECRET"}
    '';
  };

  virtualisation.oci-containers.containers.qui = {
    image = "ghcr.io/autobrr/qui:v1.37.0@sha256:73e662791712a01dd1f7565b21792a406e3478f7257937e9e0bb110614cc4075";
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
    environmentFiles = [ config.sops.templates."qui.env".path ];
    volumes = [ "/srv/apps/qui:/config" ];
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
    unitConfig.RequiresMountsFor = [ "/srv/apps/qui" ];
  };

  systemd.tmpfiles.settings."10-qui"."/srv/apps/qui".d = {
    user = "media";
    group = "media";
    mode = "0750";
  };

  services.caddy.virtualHosts."qui.${domain}".extraConfig = l.protectedSite {
    upstream = "127.0.0.1:7476";
  };
}
