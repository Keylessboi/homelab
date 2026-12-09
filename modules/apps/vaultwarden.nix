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
      DOMAIN = "https://vault.${domain}";
      ROCKET_ADDRESS = "127.0.0.1";
      ROCKET_PORT = "8222";
      SIGNUPS_ALLOWED = "false";
      # TODO: confirm remaining non-secret env (SSO_ENABLED, SSO_AUTHORITY,
      # SSO_CLIENT_ID, SMTP_*) against the source; secrets belong in the env file.
    };
    # Expected contents (names only): DATABASE_URL=postgresql://vaultwarden:<pw>@127.0.0.1:5432/vaultwarden
    # (<pw> must equal secret postgres/vaultwarden-password), ADMIN_TOKEN, SSO_CLIENT_SECRET.
    environmentFiles = [ config.sops.secrets."vaultwarden/env".path ];
    extraOptions = [ "--network=host" ];
  };

  systemd.services.podman-vaultwarden = {
    after = [ "postgresql-passwords.service" ];
    requires = [ "postgresql-passwords.service" ];
    unitConfig.RequiresMountsFor = [ "/tank/apps/vaultwarden" ];
  };

  services.caddy.virtualHosts."vault.${domain}".extraConfig = ''
    tls internal
    reverse_proxy 127.0.0.1:8222
  '';
}
