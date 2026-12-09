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
  envFile = config.homelab.doppler.secrets."authentik.env".path;
  commonEnv = {
    AUTHENTIK_POSTGRESQL__HOST = "127.0.0.1";
    AUTHENTIK_POSTGRESQL__PORT = "5432";
    AUTHENTIK_POSTGRESQL__NAME = "authentik";
    AUTHENTIK_POSTGRESQL__USER = "authentik";
    # Assumed STARTTLS submission (port 587); verify against the old cluster.
    AUTHENTIK_EMAIL__USE_TLS = "true";
    AUTHENTIK_EMAIL__TIMEOUT = "30";
  };
  unitCommon = {
    after = [ "postgresql-passwords.service" "doppler-secrets.service" ];
    requires = [ "postgresql-passwords.service" "doppler-secrets.service" ];
    unitConfig.RequiresMountsFor = [ "/srv/apps/authentik" ];
  };
in
{
  # Doppler keys: AUTHENTIK_SECRET_KEY (to add: same value as the old cluster), AUTHENTIK_DB_PASSWORD
  # (to add; becomes AUTHENTIK_POSTGRESQL__PASSWORD) and the shared SMTP_* keys (as in the
  # smtp-authentik DopplerSecret). USE_TLS/USE_SSL/TIMEOUT are plain settings below: verify
  # them against the old cluster. AUTHENTIK_BOOTSTRAP_* is not needed once the DB is restored.
  homelab.doppler.secrets."authentik.env" = {
    keys = [ "AUTHENTIK_SECRET_KEY" "SMTP_HOST" "SMTP_PORT" "SMTP_USERNAME" "SMTP_PASSWORD" "SMTP_FROM" ];
    rename = {
      SMTP_HOST = "AUTHENTIK_EMAIL__HOST";
      SMTP_PORT = "AUTHENTIK_EMAIL__PORT";
      SMTP_USERNAME = "AUTHENTIK_EMAIL__USERNAME";
      SMTP_PASSWORD = "AUTHENTIK_EMAIL__PASSWORD";
      SMTP_FROM = "AUTHENTIK_EMAIL__FROM";
    };
    compose.AUTHENTIK_POSTGRESQL__PASSWORD = "{{AUTHENTIK_DB_PASSWORD}}";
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
        "/srv/apps/authentik/media:/media"
        "/srv/apps/authentik/templates:/templates"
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
        "/srv/apps/authentik/media:/media"
        "/srv/apps/authentik/templates:/templates"
        "/srv/apps/authentik/certs:/certs"
      ];
      extraOptions = [ "--network=host" ];
    };
  };

  systemd.services.podman-authentik-server = unitCommon;
  systemd.services.podman-authentik-worker = unitCommon;

  systemd.tmpfiles.settings."10-authentik" = lib.genAttrs [
    "/srv/apps/authentik"
    "/srv/apps/authentik/media"
    "/srv/apps/authentik/templates"
    "/srv/apps/authentik/certs"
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
