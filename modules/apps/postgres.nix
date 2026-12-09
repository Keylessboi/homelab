# Single native PostgreSQL for all apps. Data lives in the default
# /var/lib/postgresql/<major> which is the rpool/postgres dataset (recordsize 16K).
# Databases: immich (services.immich), vaultwarden, authentik.
# Immich's database/user/extensions are created by services.immich (see immich.nix).
# Source deployment used CloudNativePG 18 with vectorchord, so we stay on major 18.
{ config, lib, pkgs, ... }:
let
  vwPasswordFile = config.sops.secrets."vaultwarden/VAULTWARDEN_DB_PASSWORD".path;
  akPasswordFile = config.sops.secrets."authentik/AUTHENTIK_DB_PASSWORD".path;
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

  # Keys vaultwarden/VAULTWARDEN_DB_PASSWORD and authentik/AUTHENTIK_DB_PASSWORD: the existing
  # role passwords from the old CNPG secrets (see secrets/README.md). The same values go into
  # vaultwarden.env / authentik.env. vaultwarden.env embeds the password in a URL, so it must be
  # URL-safe (CNPG-generated passwords are alphanumeric; check before exporting).
  sops.secrets."vaultwarden/VAULTWARDEN_DB_PASSWORD".owner = "postgres";
  sops.secrets."authentik/AUTHENTIK_DB_PASSWORD".owner = "postgres";

  # Set the role passwords from the sops file (the container connects over TCP
  # on 127.0.0.1 with md5/scram auth; peer auth is not possible from a container).
  systemd.services.postgresql-passwords = {
    description = "Set PostgreSQL passwords for the vaultwarden and authentik roles";
    after = [ "postgresql.target" ];
    requires = [ "postgresql.target" ];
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
