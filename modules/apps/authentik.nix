# Authentik (identity provider) as podman containers, server + worker, host networking,
# shared native PostgreSQL (database/user `authentik`, see postgres.nix). The source ran
# server+worker on k3s at 2026.8.7; the same tag is pinned so the migrated database
# (pg_dump of the cluster's authentik database, restored into the native PostgreSQL)
# starts without a schema change. Upgrade later in a separate step (forward only).
# Existing accounts, passwords, OIDC providers and outposts live in that database and
# in AUTHENTIK_SECRET_KEY, which MUST be the same value as in the old cluster.
# The embedded outpost is served by the server container on 9000 and is what Caddy's
# forward_auth talks to (see lib.nix).
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
  tag = "2026.8.7";
  image = "ghcr.io/goauthentik/server:${tag}";
  envFile = config.sops.secrets."authentik/env".path;
  commonEnv = {
    AUTHENTIK_POSTGRESQL__HOST = "127.0.0.1";
    AUTHENTIK_POSTGRESQL__PORT = "5432";
    AUTHENTIK_POSTGRESQL__NAME = "authentik";
    AUTHENTIK_POSTGRESQL__USER = "authentik";
  };
  unitCommon = {
    after = [ "postgresql-passwords.service" ];
    requires = [ "postgresql-passwords.service" ];
    unitConfig.RequiresMountsFor = [ "/tank/apps/authentik" ];
  };
in
{
  # Expected variables (names only): AUTHENTIK_SECRET_KEY (same as the old cluster),
  # AUTHENTIK_POSTGRESQL__PASSWORD (must equal secret postgres/authentik-password),
  # AUTHENTIK_EMAIL__HOST/PORT/USERNAME/PASSWORD/FROM/USE_TLS/USE_SSL/TIMEOUT.
  # The AUTHENTIK_BOOTSTRAP_* variables are not needed once the database is restored.
  sops.secrets."authentik/env" = {
    owner = "root";
    mode = "0400";
  };

  virtualisation.oci-containers.containers = {
    authentik-server = {
      inherit image;
      autoStart = true;
      cmd = [ "server" ];
      environment = commonEnv // {
        AUTHENTIK_LISTEN__HTTP = "127.0.0.1:9000";
        AUTHENTIK_LISTEN__HTTPS = "127.0.0.1:9443";
        AUTHENTIK_LISTEN__METRICS = "127.0.0.1:9300";
      };
      environmentFiles = [ envFile ];
      volumes = [
        "/tank/apps/authentik/media:/media"
        "/tank/apps/authentik/templates:/templates"
      ];
      extraOptions = [ "--network=host" ];
    };
    authentik-worker = {
      inherit image;
      autoStart = true;
      cmd = [ "worker" ];
      # Separate metrics port: both containers share the host network.
      environment = commonEnv // {
        AUTHENTIK_LISTEN__METRICS = "127.0.0.1:9301";
      };
      environmentFiles = [ envFile ];
      volumes = [
        "/tank/apps/authentik/media:/media"
        "/tank/apps/authentik/templates:/templates"
        "/tank/apps/authentik/certs:/certs"
      ];
      extraOptions = [ "--network=host" ];
    };
  };

  systemd.services.podman-authentik-server = unitCommon;
  systemd.services.podman-authentik-worker = unitCommon;

  systemd.tmpfiles.settings."10-authentik" = lib.genAttrs [
    "/tank/apps/authentik"
    "/tank/apps/authentik/media"
    "/tank/apps/authentik/templates"
    "/tank/apps/authentik/certs"
  ] (_: {
    d = { user = "root"; group = "root"; mode = "0755"; };
  });

  services.caddy.virtualHosts."authentik.${domain}".extraConfig = ''
    reverse_proxy 127.0.0.1:9000
  '';

  # Services on this host (Vaultwarden SSO with host networking) reach Authentik through
  # its public name; resolve it locally instead of hairpinning through the router.
  networking.hosts."127.0.0.1" = [ "authentik.${domain}" ];
}
