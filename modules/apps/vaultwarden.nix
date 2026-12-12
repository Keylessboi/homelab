# Vaultwarden: container (the source runs the OIDC/SSO fork "oidcwarden"; nixpkgs
# only ships mainline vaultwarden 1.37.5, and DB schema compatibility with the fork
# cannot be verified, so we keep the same image). Uses the shared native PostgreSQL
# over 127.0.0.1 (host networking). All secrets come from sops (vaultwarden.env).
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
in
{
  # Group vaultwarden: SMTP_* and BITWARDEN_INSTALLATION_ID/KEY exist (old secret
  # vaultwarden/smtp); VAULTWARDEN_SSO_CLIENT_ID/SECRET (vaultwarden-oidc) and
  # VAULTWARDEN_ADMIN_TOKEN (vaultwarden-admin) come from the old cluster Secrets; the DB password is
  # declared in postgres.nix. If there was no admin token, drop it below and set
  # DISABLE_ADMIN_TOKEN=true in `environment`.
  sops.secrets = lib.genAttrs (map (k: "vaultwarden/" + k) [
    "SMTP_HOST" "SMTP_PORT" "SMTP_USERNAME" "SMTP_PASSWORD" "SMTP_FROM"
    "BITWARDEN_INSTALLATION_ID" "BITWARDEN_INSTALLATION_KEY"
    "VAULTWARDEN_SSO_CLIENT_ID" "VAULTWARDEN_SSO_CLIENT_SECRET" "VAULTWARDEN_ADMIN_TOKEN"
  ]) (_: { });
  sops.templates."vaultwarden.env" = {
    restartUnits = [ "podman-vaultwarden.service" ];
    content = let p = config.sops.placeholder; in ''
      SMTP_HOST=${p."vaultwarden/SMTP_HOST"}
      SMTP_PORT=${p."vaultwarden/SMTP_PORT"}
      SMTP_USERNAME=${p."vaultwarden/SMTP_USERNAME"}
      SMTP_PASSWORD=${p."vaultwarden/SMTP_PASSWORD"}
      SMTP_FROM=${p."vaultwarden/SMTP_FROM"}
      PUSH_INSTALLATION_ID=${p."vaultwarden/BITWARDEN_INSTALLATION_ID"}
      PUSH_INSTALLATION_KEY=${p."vaultwarden/BITWARDEN_INSTALLATION_KEY"}
      SSO_CLIENT_ID=${p."vaultwarden/VAULTWARDEN_SSO_CLIENT_ID"}
      SSO_CLIENT_SECRET=${p."vaultwarden/VAULTWARDEN_SSO_CLIENT_SECRET"}
      ADMIN_TOKEN=${p."vaultwarden/VAULTWARDEN_ADMIN_TOKEN"}
      DATABASE_URL=postgresql://vaultwarden:${p."vaultwarden/VAULTWARDEN_DB_PASSWORD"}@127.0.0.1:5432/vaultwarden
    '';
  };

  virtualisation.oci-containers.containers.vaultwarden = {
    image = "ghcr.io/timshel/oidcwarden:v2026.9.0-3-alpine@sha256:1a907e4eba84e8f38b3e12fb52bb9579628948b8d8eff24374bb6e23b53e4471";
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
    environmentFiles = [ config.sops.templates."vaultwarden.env".path ];
    extraOptions = [ "--network=host" ];
  };

  systemd.services.podman-vaultwarden = {
    after = [ "postgresql-passwords.service" ];
    requires = [ "postgresql-passwords.service" ];
    unitConfig.RequiresMountsFor = [ "/srv/apps/vaultwarden" ];
  };

  services.caddy.virtualHosts."vaultwarden.${domain}".extraConfig = ''
    reverse_proxy 127.0.0.1:8222
  '';
}
