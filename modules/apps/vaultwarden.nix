# Vaultwarden: container (the source runs the OIDC/SSO fork "oidcwarden"; nixpkgs
# only ships mainline vaultwarden 1.37.5, and DB schema compatibility with the fork
# cannot be verified, so we keep the same image). Uses the shared native PostgreSQL
# over 127.0.0.1 (host networking). All secrets come from the sops env file.
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
in
{
  sops.secrets."vaultwarden/env" = {
    owner = "root";
    mode = "0400";
  };

  virtualisation.oci-containers.containers.vaultwarden = {
    image = "ghcr.io/timshel/oidcwarden:v2026.9.0-2-alpine";
    autoStart = true;
    volumes = [ "/tank/apps/vaultwarden:/data" ];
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
    # Expected contents (names only): DATABASE_URL=postgresql://vaultwarden:<pw>@127.0.0.1:5432/vaultwarden
    # (<pw> must equal secret postgres/vaultwarden-password), SSO_CLIENT_ID,
    # SSO_CLIENT_SECRET, SMTP_HOST/PORT/USERNAME/PASSWORD/FROM, PUSH_INSTALLATION_ID,
    # PUSH_INSTALLATION_KEY, and whatever the old deployment used for the admin page
    # (ADMIN_TOKEN, or DISABLE_ADMIN_TOKEN=true as before).
    environmentFiles = [ config.sops.secrets."vaultwarden/env".path ];
    extraOptions = [ "--network=host" ];
  };

  systemd.services.podman-vaultwarden = {
    after = [ "postgresql-passwords.service" ];
    requires = [ "postgresql-passwords.service" ];
    unitConfig.RequiresMountsFor = [ "/tank/apps/vaultwarden" ];
  };

  services.caddy.virtualHosts."vaultwarden.${domain}".extraConfig = ''
    reverse_proxy 127.0.0.1:8222
  '';
}
