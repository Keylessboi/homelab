# Notesnook self-hosted stack as podman containers on a private network
# (sync, identity, sse, monograph, mongo, garage). Images pinned by the digests
# recorded from the source deployment. All config/secrets come from sops env files.
# TODO: the exact env var set was not readable from the source (names only seen:
# MONGODB_CONNECTION_STRING, NOTESNOOK_API_SECRET, SMTP_*, GARAGE_*); verify each
# container's environment against the upstream notesnook-sync self-host compose.
{ config, lib, pkgs, ... }:
let
  domain = config.homelab.apps.domain;
  net = "notesnook";
  secret = name: config.sops.secrets.${name}.path;
  envSecrets = [
    "notesnook/sync.env"
    "notesnook/identity.env"
    "notesnook/sse.env"
    "notesnook/monograph.env"
    "notesnook/garage.toml"
  ];
  common = {
    autoStart = true;
    extraOptions = [ "--network=${net}" ];
  };
  # Hot small random-I/O state (mongo) lives on the NVMe; Garage object data (attachments)
  # and its metadata/identity keys stay on tank.
  mongoDir = "/srv/apps/notesnook-mongo";
  requiresNet = {
    after = [ "podman-network-${net}.service" ];
    requires = [ "podman-network-${net}.service" ];
    unitConfig.RequiresMountsFor = [ "/tank/apps/notesnook" mongoDir ];
  };
in
{
  sops.secrets = lib.genAttrs envSecrets (_: {
    owner = "root";
    mode = "0400";
  });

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
    mongoDir
    "/tank/apps/notesnook/garage"
    "/tank/apps/notesnook/garage/meta"
    "/tank/apps/notesnook/garage/data"
    "/tank/apps/notesnook/identity"
  ] (_: {
    d = {
      user = "root";
      group = "root";
      mode = "0750";
    };
  });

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
        "${secret "notesnook/garage.toml"}:/etc/garage.toml:ro"
        "/tank/apps/notesnook/garage/meta:/var/lib/garage/meta"
        "/tank/apps/notesnook/garage/data:/var/lib/garage/data"
      ];
      ports = [ "127.0.0.1:3900:3900" ];
    };

    notesnook-identity = common // {
      image = "docker.io/streetwriters/identity@sha256:e7f6cd9c23678722573617912412a968a66e7b6c8999f45834f15f66be66f6f1";
      environmentFiles = [ (secret "notesnook/identity.env") ];
      volumes = [ "/tank/apps/notesnook/identity:/keys" ];
      ports = [ "127.0.0.1:8264:8264" ];
      dependsOn = [ "notesnook-db" ];
    };

    notesnook-sync = common // {
      image = "docker.io/streetwriters/notesnook-sync@sha256:da8e45256dd2a1e2930f0ff347b637bc05b28136b3f2d2b050ffd9dc5e319db4";
      environmentFiles = [ (secret "notesnook/sync.env") ];
      ports = [ "127.0.0.1:5264:5264" ];
      dependsOn = [ "notesnook-db" "notesnook-garage" "notesnook-identity" ];
    };

    notesnook-sse = common // {
      image = "docker.io/streetwriters/sse@sha256:6e1b52f220107dead2b139503a86366cefb0003a76a975c7c032164b5434d5a4";
      environmentFiles = [ (secret "notesnook/sse.env") ];
      ports = [ "127.0.0.1:7264:7264" ];
      dependsOn = [ "notesnook-sync" ];
    };

    notesnook-monograph = common // {
      image = "docker.io/streetwriters/monograph@sha256:1b7fcf885c8d3cb33ba74354ee32970430f7a6e992de96b61de2e8a310330a66";
      environmentFiles = [ (secret "notesnook/monograph.env") ];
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
