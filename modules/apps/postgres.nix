# Single native PostgreSQL for all apps. Data lives in the default
# /var/lib/postgresql/<major> which is the rpool/postgres dataset (recordsize 16K).
# Databases: immich (services.immich), vaultwarden, authentik.
# Immich's database/user/extensions are created by services.immich (see immich.nix).
# Source deployment used CloudNativePG 18 with vectorchord, so we stay on major 18.
{ config, lib, pkgs, ... }:
let
  vwPasswordFile = config.homelab.doppler.secrets."postgres-vaultwarden-password".path;
  akPasswordFile = config.homelab.doppler.secrets."postgres-authentik-password".path;
in
{
  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_18;
    # TCP only on loopback: the Vaultwarden container runs with host networking.
    enableTCPIP = false;
    ensureDatabases = [ "vaultwarden" "authentik" ];
    ensureUsers = [
      {
        name = "authentik";
        ensureDBOwnership = true;
        ensureClauses.login = true;
      }
      {
        name = "vaultwarden";
        ensureDBOwnership = true;
        ensureClauses.login = true;
      }
    ];
    settings = {
      # Conservative sizing for a 23 GB RAM box shared with many services.
      shared_buffers = "1GB";
      effective_cache_size = "4GB";
      maintenance_work_mem = "256MB";
      # ZFS copy-on-write already prevents torn pages; keep the default
      # full_page_writes on anyway (safe) and just lower write amplification.
      wal_compression = "zstd";
    };
  };

  # Doppler keys VAULTWARDEN_DB_PASSWORD / AUTHENTIK_DB_PASSWORD (to add, see secrets/README.md).
  # Use URL-safe values (e.g. `openssl rand -hex 24`): vaultwarden.env embeds the password in a URL.
  homelab.doppler.secrets = {
    "postgres-vaultwarden-password" = {
      format = "file";
      keys = [ "VAULTWARDEN_DB_PASSWORD" ];
      owner = "postgres";
      group = "postgres";
    };
    "postgres-authentik-password" = {
      format = "file";
      keys = [ "AUTHENTIK_DB_PASSWORD" ];
      owner = "postgres";
      group = "postgres";
    };
  };

  # Set the Vaultwarden role password from Doppler (the container connects over TCP
  # on 127.0.0.1 with md5/scram auth; peer auth is not possible from a container).
  systemd.services.postgresql-passwords = {
    description = "Set PostgreSQL passwords for the vaultwarden and authentik roles";
    after = [ "postgresql.target" "doppler-secrets.service" ];
    requires = [ "postgresql.target" "doppler-secrets.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ config.services.postgresql.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "postgres";
    };
    script = ''
      psql -v ON_ERROR_STOP=1 -d postgres <<'EOSQL'
      \set pw `cat ${vwPasswordFile}`
      ALTER ROLE vaultwarden WITH LOGIN PASSWORD :'pw';
      EOSQL
      psql -v ON_ERROR_STOP=1 -d postgres <<'EOSQL'
      \set pw `cat ${akPasswordFile}`
      ALTER ROLE authentik WITH LOGIN PASSWORD :'pw';
      EOSQL
    '';
  };

  # Nightly per-database dumps (one postgresqlBackup-<db>.service + timer each).
  services.postgresqlBackup = {
    enable = true;
    databases = [ "immich" "vaultwarden" "authentik" ];
    location = "/tank/backups/postgres";
    startAt = "*-*-* 02:30:00";
    compression = "zstd";
    compressionLevel = 9;
  };

  systemd.services.postgresqlBackup-immich.unitConfig.RequiresMountsFor = [ "/tank/backups/postgres" ];
  systemd.services.postgresqlBackup-vaultwarden.unitConfig.RequiresMountsFor = [ "/tank/backups/postgres" ];
  systemd.services.postgresqlBackup-authentik.unitConfig.RequiresMountsFor = [ "/tank/backups/postgres" ];
}
