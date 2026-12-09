# Authentik (identity provider) as podman containers, server + worker, host networking,
# shared native PostgreSQL (database/user `authentik`, see postgres.nix). The source ran
# server+worker on k3s; the image tag was not recoverable from the cluster, so this pins
# the latest stable release at time of writing.
# TODO: match the version of the migrated database (authentik only migrates forward;
# do not start a version OLDER than the dump). Verify env names for that release.
# Recent releases no longer need redis (state lives in PostgreSQL).
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
  tag = "2026.11.0";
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
  # Expected variables (names only): AUTHENTIK_SECRET_KEY, AUTHENTIK_POSTGRESQL__PASSWORD
  # (must equal secret postgres/authentik-password), optional AUTHENTIK_EMAIL__*.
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

  services.caddy.virtualHosts."auth.${domain}".extraConfig = ''
    tls internal
    reverse_proxy 127.0.0.1:9000
  '';
}
