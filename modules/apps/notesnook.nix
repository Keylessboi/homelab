# Notesnook self-hosted stack as podman containers on a private network
# (sync, identity, sse, monograph, mongo, garage). Images pinned by the digests
# recorded from the source deployment. All config/secrets come from sops (rendered env files).
# TODO: the exact env var set was not readable from the source (names only seen:
# MONGODB_CONNECTION_STRING, NOTESNOOK_API_SECRET, SMTP_*, GARAGE_*); verify each
# container's environment against the upstream notesnook-sync self-host compose.
{ config, lib, pkgs, ... }:
let
  domain = config.homelab.apps.domain;
  net = "notesnook";
  secret = name: config.sops.templates.${name}.path;
  # MongoDB runs in this stack (replica set rs0), so the connection string is not a secret.
  # The database name is also put in the URL path: identity derives its Mongo settings from it.
  mongoUrl = db: "mongodb://notesnook-db:27017/${db}?replicaSet=rs0";
  common = {
    autoStart = true;
    extraOptions = [ "--network=${net}" ];
  };
  # Hot small random-I/O state (mongo) lives on the NVMe; Garage object data (attachments)
  # and its metadata/identity keys stay on tank.
  mongoDir = "/srv/apps/notesnook-mongo";
  # Server-to-server addressing (container names on the private network) plus the public
  # URLs handed to clients. Without SELF_HOSTED and the *_SERVER_HOST/PORT pairs the .NET
  # services default to http://localhost:80 for their peers and sit in a silent retry loop
  # at startup (no listener, no log output).
  peers = ''
    SELF_HOSTED=1
    IDENTITY_SERVER_HOST=notesnook-identity
    IDENTITY_SERVER_PORT=8264
    IDENTITY_SERVER_URL=https://notesnook-auth.${domain}
    SSE_SERVER_HOST=notesnook-sse
    SSE_SERVER_PORT=7264
    MONOGRAPH_PUBLIC_URL=https://notesnook-mono.${domain}
  '';
  # The old cluster's ConfigMap `notesnook-env` was injected into all four app containers
  # (envFrom). The hosts/ports are in `peers`; these are the rest. DISABLE_SIGNUPS=true is what
  # keeps the public identity endpoint from creating accounts for strangers (the cutover lost
  # it once: the env set was rebuilt from upstream names instead of copied).
  # KNOWN_PROXIES and NOTESNOOK_CORS_ORIGINS were empty in the old ConfigMap and stay unset.
  appEnv = ''
    DISABLE_SIGNUPS=true
    INSTANCE_NAME=sandstorm
    NOTESNOOK_APP_PUBLIC_URL=https://app.notesnook.com
    NOTESNOOK_API_PUBLIC_URL=https://notesnook-api.${domain}
    AUTH_SERVER_PUBLIC_URL=https://notesnook-auth.${domain}
    ATTACHMENTS_SERVER_PUBLIC_URL=https://notesnook-files.${domain}
  '';
  idOwner = { user = "1000"; group = "1000"; mode = "0750"; };
  requiresNet = {
    after = [ "podman-network-${net}.service" ];
    requires = [ "podman-network-${net}.service" ];
    unitConfig.RequiresMountsFor = [ "/tank/apps/notesnook" mongoDir ];
  };
in
{
  # Group notesnook: NOTESNOOK_API_SECRET, NOTESNOOK_GARAGE_ACCESS_KEY, NOTESNOOK_GARAGE_SECRET_KEY,
  # NOTESNOOK_GARAGE_RPC_SECRET, NOTESNOOK_GARAGE_ADMIN_TOKEN and SMTP_HOST/PORT/USERNAME/PASSWORD.
  # The target env var names below are the upstream self-host names; TODO verify them (see the
  # note at the top of this file).
  sops.secrets = lib.genAttrs (map (k: "notesnook/" + k) [
    "NOTESNOOK_API_SECRET" "NOTESNOOK_GARAGE_ACCESS_KEY" "NOTESNOOK_GARAGE_SECRET_KEY"
    "NOTESNOOK_GARAGE_RPC_SECRET" "NOTESNOOK_GARAGE_ADMIN_TOKEN"
    "SMTP_HOST" "SMTP_PORT" "SMTP_USERNAME" "SMTP_PASSWORD"
  ]) (_: { });
  sops.templates = let p = config.sops.placeholder; in {
    "notesnook-sync.env" = {
      restartUnits = [ "podman-notesnook-sync.service" ];
      content = ''
        NOTESNOOK_API_SECRET=${p."notesnook/NOTESNOOK_API_SECRET"}
        S3_ACCESS_KEY_ID=${p."notesnook/NOTESNOOK_GARAGE_ACCESS_KEY"}
        S3_ACCESS_KEY=${p."notesnook/NOTESNOOK_GARAGE_SECRET_KEY"}
        SMTP_HOST=${p."notesnook/SMTP_HOST"}
        SMTP_PORT=${p."notesnook/SMTP_PORT"}
        SMTP_USERNAME=${p."notesnook/SMTP_USERNAME"}
        SMTP_PASSWORD=${p."notesnook/SMTP_PASSWORD"}
        MONGODB_CONNECTION_STRING=${mongoUrl "notesnook"}
        MONGODB_DATABASE_NAME=notesnook
        S3_SERVICE_URL=https://notesnook-files.${domain}
        S3_INTERNAL_SERVICE_URL=http://notesnook-garage:3900
        S3_REGION=garage
        S3_BUCKET_NAME=attachments
        NOTESNOOK_APP_HOST=https://app.notesnook.com
        NOTESNOOK_SERVER_PORT=5264
        ${peers}${appEnv}'';
    };
    "notesnook-identity.env" = {
      restartUnits = [ "podman-notesnook-identity.service" ];
      content = ''
        NOTESNOOK_API_SECRET=${p."notesnook/NOTESNOOK_API_SECRET"}
        MONGODB_CONNECTION_STRING=${mongoUrl "identity"}
        MONGODB_DATABASE_NAME=identity
        AUTH_SERVER_URL=https://notesnook-auth.${domain}
        NOTESNOOK_SERVER_URL=https://notesnook-api.${domain}
        NOTESNOOK_APP_HOST=https://app.notesnook.com
        NOTESNOOK_SERVER_HOST=notesnook-sync
        NOTESNOOK_SERVER_PORT=5264
        ${peers}${appEnv}'';
    };
    "notesnook-sse.env" = {
      restartUnits = [ "podman-notesnook-sse.service" ];
      content = ''
        NOTESNOOK_API_SECRET=${p."notesnook/NOTESNOOK_API_SECRET"}
        ${peers}${appEnv}'';
    };
    "notesnook-monograph.env" = {
      restartUnits = [ "podman-notesnook-monograph.service" ];
      content = ''
        NOTESNOOK_API_SECRET=${p."notesnook/NOTESNOOK_API_SECRET"}
        MONGODB_CONNECTION_STRING=${mongoUrl "notesnook"}
        MONGODB_DATABASE_NAME=notesnook
        API_HOST=http://notesnook-sync:5264/
        PUBLIC_URL=https://notesnook-mono.${domain}
        HOST=0.0.0.0
        PORT=3000
        ${appEnv}'';
    };
    # Garage config: only the secrets are from sops. TODO verify the rest against the
    # source garage.toml (it was not readable when this module was written).
    "notesnook-garage.toml" = {
      restartUnits = [ "podman-notesnook-garage.service" ];
      content = ''
        metadata_dir = "/var/lib/garage/meta"
        data_dir = "/var/lib/garage/data"
        db_engine = "sqlite"
        replication_factor = 1
        rpc_bind_addr = "0.0.0.0:3901"
        rpc_secret = "${p."notesnook/NOTESNOOK_GARAGE_RPC_SECRET"}"

        [s3_api]
        s3_region = "garage"
        api_bind_addr = "0.0.0.0:3900"

        [admin]
        api_bind_addr = "0.0.0.0:3903"
        admin_token = "${p."notesnook/NOTESNOOK_GARAGE_ADMIN_TOKEN"}"
      '';
    };
  };

  systemd.services."podman-network-${net}" = {
    description = "Podman network for Notesnook";
    wantedBy = [ "multi-user.target" ];
    before = [
      "podman-notesnook-db.service"
      "podman-notesnook-garage.service"
      "podman-notesnook-identity.service"
      "podman-notesnook-sync.service"
      "podman-notesnook-sse.service"
      "podman-notesnook-monograph.service"
    ];
    path = [ pkgs.podman ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = "podman network exists ${net} || podman network create ${net}";
  };

  systemd.tmpfiles.settings."10-notesnook" = lib.genAttrs [
    "/tank/apps/notesnook/garage"
    "/tank/apps/notesnook/garage/meta"
    "/tank/apps/notesnook/garage/data"
    "/tank/apps/notesnook/identity"
    "/tank/apps/notesnook/identity/keystore"
    "/tank/apps/notesnook/identity/dataprotection"
  ] (_: {
    d = {
      user = "root";
      group = "root";
      mode = "0750";
    };
  }) // {
    # The mongo image runs mongod as uid/gid 999. A root-owned "d" rule here made every
    # nixos switch (systemd-tmpfiles-resetup) chown /data/db back to root while mongod ran,
    # so WiredTiger hit EACCES on its journal dir, panicked and dumped core.
    ${mongoDir}.d = { user = "999"; group = "999"; mode = "0750"; };
    # The identity image runs as uid 1000 (dotnetuser); it must own the key directories.
    "/tank/apps/notesnook/identity/keystore" = { d = idOwner; Z = idOwner; };
    "/tank/apps/notesnook/identity/dataprotection" = { d = idOwner; Z = idOwner; };
  };

  virtualisation.oci-containers.containers = {
    notesnook-db = common // {
      image = "docker.io/library/mongo:8.0.32@sha256:d0d926f94df099bff534b7ee5b5986458131a22489dfff8664509af0c1e2ca9c";
      volumes = [ "${mongoDir}:/data/db" ];
      # TODO: upstream self-host runs mongo as a single-node replica set (rs0) and
      # needs `rs.initiate()` once; confirm against the source StatefulSet.
      cmd = [ "--replSet" "rs0" "--bind_ip_all" ];
    };

    notesnook-garage = common // {
      image = "docker.io/dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013";
      volumes = [
        "${secret "notesnook-garage.toml"}:/etc/garage.toml:ro"
        "/tank/apps/notesnook/garage/meta:/var/lib/garage/meta"
        "/tank/apps/notesnook/garage/data:/var/lib/garage/data"
      ];
      ports = [ "127.0.0.1:3900:3900" ];
    };

    notesnook-identity = common // {
      image = "docker.io/streetwriters/identity@sha256:e7f6cd9c23678722573617912412a968a66e7b6c8999f45834f15f66be66f6f1";
      environmentFiles = [ (secret "notesnook-identity.env") ];
      # The source pod mounted the keys PVC with two subPaths: keystore -> /app/keystore (token
      # signing keys) and dataprotection -> /app/.aspnet/DataProtection-Keys (cookie/data
      # protection keys). Losing either logs everyone out; keep both on tank.
      volumes = [
        "/tank/apps/notesnook/identity/keystore:/app/keystore"
        "/tank/apps/notesnook/identity/dataprotection:/app/.aspnet/DataProtection-Keys"
      ];
      ports = [ "127.0.0.1:8264:8264" ];
      dependsOn = [ "notesnook-db" ];
    };

    notesnook-sync = common // {
      image = "docker.io/streetwriters/notesnook-sync@sha256:da8e45256dd2a1e2930f0ff347b637bc05b28136b3f2d2b050ffd9dc5e319db4";
      environmentFiles = [ (secret "notesnook-sync.env") ];
      ports = [ "127.0.0.1:5264:5264" ];
      dependsOn = [ "notesnook-db" "notesnook-garage" "notesnook-identity" ];
    };

    notesnook-sse = common // {
      image = "docker.io/streetwriters/sse@sha256:6e1b52f220107dead2b139503a86366cefb0003a76a975c7c032164b5434d5a4";
      environmentFiles = [ (secret "notesnook-sse.env") ];
      ports = [ "127.0.0.1:7264:7264" ];
      dependsOn = [ "notesnook-sync" ];
    };

    notesnook-monograph = common // {
      image = "docker.io/streetwriters/monograph@sha256:1b7fcf885c8d3cb33ba74354ee32970430f7a6e992de96b61de2e8a310330a66";
      environmentFiles = [ (secret "notesnook-monograph.env") ];
      ports = [ "127.0.0.1:3000:3000" ];
      dependsOn = [ "notesnook-sync" ];
    };
  };

  # Kept in a nested module so it merges with the network unit defined above.
  imports = [ { systemd.services = lib.genAttrs [
    "podman-notesnook-db"
    "podman-notesnook-garage"
    "podman-notesnook-identity"
    "podman-notesnook-sync"
    "podman-notesnook-sse"
    "podman-notesnook-monograph"
  ] (_: requiresNet); } ];

  # Public hostnames kept from the previous cluster.
  services.caddy.virtualHosts = {
    "notesnook-api.${domain}".extraConfig = ''
      reverse_proxy 127.0.0.1:5264
    '';
    "notesnook-auth.${domain}".extraConfig = ''
      reverse_proxy 127.0.0.1:8264
    '';
    "notesnook-events.${domain}".extraConfig = ''
      reverse_proxy 127.0.0.1:7264
    '';
    "notesnook-mono.${domain}".extraConfig = ''
      reverse_proxy 127.0.0.1:3000
    '';
    # Garage S3 endpoint (attachments), port 3900 in the source service.
    "notesnook-files.${domain}".extraConfig = ''
      reverse_proxy 127.0.0.1:3900
    '';
  };
}
