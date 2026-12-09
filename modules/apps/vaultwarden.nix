# Vaultwarden: container (the source runs the OIDC/SSO fork "oidcwarden"; nixpkgs
# only ships mainline vaultwarden 1.37.5, and DB schema compatibility with the fork
# cannot be verified, so we keep the same image). Uses the shared native PostgreSQL
# over 127.0.0.1 (host networking). All secrets come from Doppler (vaultwarden.env).
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
in
{
  # Doppler keys: SMTP_* and BITWARDEN_INSTALLATION_ID/KEY exist (smtp-vaultwarden
  # DopplerSecret); VAULTWARDEN_DB_PASSWORD, VAULTWARDEN_SSO_CLIENT_ID,
  # VAULTWARDEN_SSO_CLIENT_SECRET (and VAULTWARDEN_ADMIN_TOKEN if the old deployment had
  # an admin token) are to be added. If there is no admin token, set DISABLE_ADMIN_TOKEN=true
  # in `environment` below as before.
  homelab.doppler.secrets."vaultwarden.env" = {
    keys = [
      "SMTP_HOST" "SMTP_PORT" "SMTP_USERNAME" "SMTP_PASSWORD" "SMTP_FROM"
      "BITWARDEN_INSTALLATION_ID" "BITWARDEN_INSTALLATION_KEY"
      "VAULTWARDEN_SSO_CLIENT_ID" "VAULTWARDEN_SSO_CLIENT_SECRET" "VAULTWARDEN_ADMIN_TOKEN"
    ];
    rename = {
      BITWARDEN_INSTALLATION_ID = "PUSH_INSTALLATION_ID";
      BITWARDEN_INSTALLATION_KEY = "PUSH_INSTALLATION_KEY";
      VAULTWARDEN_SSO_CLIENT_ID = "SSO_CLIENT_ID";
      VAULTWARDEN_SSO_CLIENT_SECRET = "SSO_CLIENT_SECRET";
      VAULTWARDEN_ADMIN_TOKEN = "ADMIN_TOKEN";
    };
    compose.DATABASE_URL = "postgresql://vaultwarden:{{VAULTWARDEN_DB_PASSWORD}}@127.0.0.1:5432/vaultwarden";
  };

  virtualisation.oci-containers.containers.vaultwarden = {
    image = "ghcr.io/timshel/oidcwarden:v2026.9.0-2-alpine";
    autoStart = true;
    volumes = [ "/srv/apps/vaultwarden:/data" ];
    environment = {
      DOMAIN = "https://vaultwarden.${domain}";
      ROCKET_ADDRESS = "127.0.0.1";
      ROCKET_PORT = "8222";
      WEBSOCKET_ENABLED = "true";
      SIGNUPS_ALLOWED = "false";
      SMTP_FROM_NAME = "Vaultwarden";
      SMTP_SECURITY = "starttls";
      PUSH_ENABLED = "true";
      SSO_ENABLED = "true";
      SSO_ONLY = "false";
      SSO_SIGNUPS_ALLOWED = "true";
      SSO_SIGNUPS_MATCH_EMAIL = "true";
      SSO_SCOPES = "email profile openid offline_access";
      SSO_AUTHORITY = "https://authentik.${domain}/application/o/vaultwarden/";
    };
    environmentFiles = [ config.homelab.doppler.secrets."vaultwarden.env".path ];
    extraOptions = [ "--network=host" ];
  };

  systemd.services.podman-vaultwarden = {
    after = [ "postgresql-passwords.service" "doppler-secrets.service" ];
    requires = [ "postgresql-passwords.service" "doppler-secrets.service" ];
    unitConfig.RequiresMountsFor = [ "/srv/apps/vaultwarden" ];
  };

  services.caddy.virtualHosts."vaultwarden.${domain}".extraConfig = ''
    reverse_proxy 127.0.0.1:8222
  '';
}
