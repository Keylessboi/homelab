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
  image = "ghcr.io/goauthentik/server:${tag}@sha256:1675a017c46ba7f4f15333aeafeeb64538c581673bcbcd36af872cdf7de4e7f7";
  envFile = config.sops.templates."authentik.env".path;
  commonEnv = {
    AUTHENTIK_POSTGRESQL__HOST = "127.0.0.1";
    AUTHENTIK_POSTGRESQL__PORT = "5432";
    AUTHENTIK_POSTGRESQL__NAME = "authentik";
    AUTHENTIK_POSTGRESQL__USER = "authentik";
    # STARTTLS submission (port 587), verified against the old cluster's pod env.
    AUTHENTIK_EMAIL__USE_TLS = "true";
    AUTHENTIK_EMAIL__TIMEOUT = "30";
    # Explicit, as in the old cluster (no telemetry, no TLS wrapper mode).
    AUTHENTIK_EMAIL__USE_SSL = "false";
    AUTHENTIK_ERROR_REPORTING__ENABLED = "false";
  };
  unitCommon = {
    after = [ "postgresql-passwords.service" ];
    requires = [ "postgresql-passwords.service" ];
    unitConfig.RequiresMountsFor = [ "/srv/apps/authentik" ];
  };
in
{
  # Group authentik: AUTHENTIK_SECRET_KEY (MUST equal the old cluster's value; old secret
  # authentik/authentik-secret-key) and the SMTP_* values (old secret authentik/smtp). The DB
  # password (authentik/AUTHENTIK_DB_PASSWORD) is declared in postgres.nix and becomes
  # AUTHENTIK_POSTGRESQL__PASSWORD. USE_TLS/TIMEOUT are plain settings above: verify them against
  # the old cluster. AUTHENTIK_BOOTSTRAP_* is not needed once the DB is restored.
  sops.secrets = lib.genAttrs (map (k: "authentik/" + k) [
    "AUTHENTIK_SECRET_KEY" "SMTP_HOST" "SMTP_PORT" "SMTP_USERNAME" "SMTP_PASSWORD" "SMTP_FROM"
  ]) (_: { });
  sops.templates."authentik.env" = {
    restartUnits = [ "podman-authentik-server.service" "podman-authentik-worker.service" ];
    content = let p = config.sops.placeholder; in ''
      AUTHENTIK_SECRET_KEY=${p."authentik/AUTHENTIK_SECRET_KEY"}
      AUTHENTIK_EMAIL__HOST=${p."authentik/SMTP_HOST"}
      AUTHENTIK_EMAIL__PORT=${p."authentik/SMTP_PORT"}
      AUTHENTIK_EMAIL__USERNAME=${p."authentik/SMTP_USERNAME"}
      AUTHENTIK_EMAIL__PASSWORD=${p."authentik/SMTP_PASSWORD"}
      AUTHENTIK_EMAIL__FROM=${p."authentik/SMTP_FROM"}
      AUTHENTIK_POSTGRESQL__PASSWORD=${p."authentik/AUTHENTIK_DB_PASSWORD"}
    '';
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
        AUTHENTIK_LISTEN__HTTP = "127.0.0.1:9002";
        AUTHENTIK_LISTEN__HTTPS = "127.0.0.1:9444";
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

  # Big by design (D-20261214-1): gunicorn with preload_app plus 2 web workers (authentik defaults
  # web.workers=2, threads=4, max_requests=1000) holds about 250 MiB anon per process, ~650-700 MiB in
  # total, and the workers are recycled by max_requests, so it is not a leak. Exempt from the leakwatch
  # size rule only; growth and OOM checks still apply.
  homelab.leakwatch.bigUnits = [ "podman-authentik-server.service" ];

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
