# Optional helpers from the old qBittorrent pod and the Apple Music stack, as podman containers.
# Every one is DISABLED by default (homelab.music.custom.<name>.enable): configuration was not
# readable from the source (env names only) and the Apple Music images are local builds.
# Ported elsewhere and ENABLED: cellarr (+sidecar), lidarr-downloader, lucida-solver
# (cellarr.nix), octo stack (octo.nix), qui (qui.nix).
# Containers needing the VPN join the airvpn network namespace created by VPN-Confinement
# (podman --network=ns:/run/netns/airvpn); the host reaches them at the namespace address.
# Spatial audio (spatial-sidecar) is retired and intentionally not ported.
{ config, lib, ... }:
let
  l = import ../lib.nix { inherit lib; };
  cfg = config.homelab.music.custom;
  vpnNet = [ "--network=ns:/run/netns/airvpn" ];
  vpnUnit = {
    after = [ "airvpn.service" ];
    bindsTo = [ "airvpn.service" ];
  };

  defs = {
    seedboxapi = {
      # MyAnonamouse seedbox IP updater; must egress through the VPN to report its IP.
      image = "docker.io/myanonamouse/seedboxapi:20250413-0519@sha256:4712ede49e8c17ca1aee4cf61a145e249ddbb9498390b469c64b0b3086628259";
      vpn = true;
      # env var name = "<group>/<KEY>" in secrets/secrets.yaml
      secretEnv.mam_id = "mam/MAM_ID";
      volumes = [ "/tank/apps/seedboxapi:/config" ];
      environment = { interval = "60"; TZ = "UTC"; };
      # TODO: the cluster mounted the session cookie as a file (/run/secrets/mam/mam-id) and ran
      # `mam_id=$(cat ...) /wrapper.sh` in a loop; adapt the entrypoint or pass mam_id via env.
    };
    socks5 = {
      # Plain SOCKS5 proxy inside the VPN namespace (port 1080), as the old pod's sidecar.
      image = "docker.io/serjs/go-socks5-proxy:latest@sha256:0af522996f402c03ecd985a87997158eabeb28935365e3a384df37eafcf740ea";
      vpn = true;
      volumes = [ ];
      environment = { PROXY_PORT = "1080"; };
    };
    applemusic-wrapper = {
      # Apple Music wrapper-lite (port 8080). TODO: image wrapper-lite-src:0.1.0 is a local build in
      # the cluster (not in a registry); also needs WRAPPER_DEVICE_INFO and the logged-in state dir
      # (old PVC applemusic-wrapper-state -> /srv/apps/cellarr/applemusic-wrapper-state), command:
      # /app/wrapper-lite-rootless --host 0.0.0.0 --port 8080 --device-info "$WRAPPER_DEVICE_INFO"
      # --base-dir /data/data/com.apple.android.music/files
      image = "localhost/wrapper-lite-src:0.1.0";
      vpn = false;
      volumes = [ "/srv/apps/cellarr/applemusic-wrapper-state:/app/rootfs/data/data/com.apple.android.music/files" ];
      environment = { };
      aliases = [ "applemusic-wrapper.applemusic-wrapper.svc.cluster.local" ];
    };
    applemusic-decryptor = {
      # Serves lidarr.<domain>/applemusic (cellarr.nix). TODO: image applemusic-decryptor:0.3.3 is a
      # local build in the cluster; the pod ran `python3 /app/app.py`.
      image = "localhost/applemusic-decryptor:0.3.3";
      vpn = false;
      volumes = [ "/tank/media:/data" ];
      environment = {
        OUTPUT_DIR = "/data/torrents/apple";
        PORT = "8080";
        JOB_DELAY_SECONDS = "10";
        MAX_CONCURRENT = "1";
        REQUIRE_PROXY = "0";
        LITE_SERVER = "http://applemusic-wrapper:8080";
      };
      ports = [ "127.0.0.1:8688:8080" ];
      aliases = [ "applemusic-decryptor.lidarr.svc.cluster.local" ];
    };
  };
in
{
  options.homelab.music.custom = lib.mapAttrs (_: _: {
    enable = lib.mkEnableOption "this container";
  }) defs;

  config = lib.mkMerge (lib.mapAttrsToList (name: d: lib.mkIf cfg.${name}.enable {
    sops.secrets = lib.genAttrs (lib.attrValues (d.secretEnv or { })) (_: { });
    sops.templates."${name}.env" = {
      restartUnits = [ "podman-${name}.service" ];
      content = lib.concatStrings (lib.mapAttrsToList
        (env: key: "${env}=${config.sops.placeholder.${key}}\n") (d.secretEnv or { }));
    };
    virtualisation.oci-containers.containers.${name} = {
      inherit (d) image volumes environment;
      ports = d.ports or [ ];
      autoStart = true;
      environmentFiles = [ config.sops.templates."${name}.env".path ];
      extraOptions =
        if d.vpn then vpnNet
        else [ "--network=${l.netName}" "--network-alias=${name}" ]
          ++ map (a: "--network-alias=${a}") (d.aliases or [ ]);
    };
    systemd.services."podman-${name}" =
      if d.vpn then vpnUnit
      else {
        after = [ "podman-network-${l.netName}.service" ];
        requires = [ "podman-network-${l.netName}.service" ];
      };
  }) defs);
}
