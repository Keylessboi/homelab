# Unpackaged helpers from the source deployment as podman containers. Every one is
# DISABLED by default (homelab.music.custom.<name>.enable) because their configuration
# was not readable from the source (env names only) and some image refs are incomplete.
# Containers needing the VPN join the airvpn network namespace created by VPN-Confinement
# (podman --network=ns:/run/netns/airvpn); the host reaches them at the namespace address.
# Spatial audio (spatial-sidecar) is retired and intentionally not ported.
{ config, lib, ... }:
let
  cfg = config.homelab.music.custom;
  vpnNet = [ "--network=ns:/run/netns/airvpn" ];
  vpnUnit = {
    after = [ "airvpn.service" ];
    bindsTo = [ "airvpn.service" ];
  };

  defs = {
    octo = {
      # Subsonic downloader/proxy. TODO: env (Soulseek URL/key, Lidarr, Last.fm, ntfy,
      # Subsonic) and data path unknown; talks to slskd inside the namespace -> join VPN.
      image = "ghcr.io/winters27/octo:2026.11.15";
      vpn = true;
      volumes = [ "/tank/apps/octo:/config" ];
    };
    lidarr-downloader = {
      # TODO: source tag unknown (image angrido/lidarr-downloader); pin a tag/digest.
      image = "docker.io/angrido/lidarr-downloader:latest";
      vpn = false;
      volumes = [ "/tank/media/downloads:/downloads" ];
    };
    cellarr = {
      # TODO: source ref is a digest of ghcr.io/keylessboi/cellarr that was only seen
      # truncated; replace with the full digest or a tag. Sidecar hotio lidarr not ported.
      image = "ghcr.io/keylessboi/cellarr:latest";
      vpn = false;
      volumes = [ "/tank/apps/cellarr:/config" ];
    };
    seedboxapi = {
      # MyAnonamouse seedbox IP updater; must egress through the VPN to report its IP.
      image = "docker.io/myanonamouse/seedboxapi:20250413-0519";
      vpn = true;
      volumes = [ "/tank/apps/seedboxapi:/config" ];
    };
    socks5 = {
      # TODO: source pinned a digest (truncated in notes); pin tag/digest. Port 1080 in-namespace.
      image = "docker.io/serjs/go-socks5-proxy:latest";
      vpn = true;
      volumes = [ ];
    };
    applemusic-wrapper = {
      # TODO: image wrapper-lite-src:0.1.0 registry unknown.
      image = "localhost/wrapper-lite-src:0.1.0";
      vpn = false;
      volumes = [ ];
    };
    applemusic-decryptor = {
      # TODO: image applemusic-decryptor:0.3.3 registry unknown.
      image = "localhost/applemusic-decryptor:0.3.3";
      vpn = false;
      volumes = [ ];
    };
  };
in
{
  options.homelab.music.custom = lib.mapAttrs (_: _: {
    enable = lib.mkEnableOption "this container";
  }) defs;

  config = lib.mkMerge (lib.mapAttrsToList (name: d: lib.mkIf cfg.${name}.enable {
    sops.secrets."${name}/env" = {
      owner = "root";
      mode = "0400";
    };
    virtualisation.oci-containers.containers.${name} = {
      inherit (d) image volumes;
      autoStart = true;
      environmentFiles = [ config.sops.secrets."${name}/env".path ];
      extraOptions = lib.optionals d.vpn vpnNet;
    };
    systemd.services."podman-${name}" = lib.mkIf d.vpn vpnUnit;
  }) defs);
}
