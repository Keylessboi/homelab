# The music library is Opus (VBR 192 kbps) in its own ZFS dataset, tank/media/music.
# Rules, pipeline and commands: docs/music-opus.md. Cutover: docs/music-cutover.md.
#  - music-dataset      creates the dataset (inherits tank's encryption; recordsize 1M, atime off) and
#                       keeps its mountpoint: the staging path while the migration is active, then
#                       /tank/media/library/music once it is switched (only onto an empty directory).
#  - music-opus         the converter (scripts/music-opus.py): `mirror` for the migration
#                       (music-migration-transcode, see migration.nix) and `inplace` for the timer below.
#  - music-opus-convert converts new lossless stereo files of the library in place every 30 min (files
#                       younger than 30 min are left alone), verifies, removes the source, then asks cellarr
#                       to rescan. Lossy files and multichannel lossless are never touched.
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.music.opus;
  active = config.homelab.music.migration.active;
  libPath = "/tank/media/library/music";
  libRoot = if active then cfg.stagingMount else libPath;
  zfs = "${config.boot.zfs.package}/bin/zfs";

  py = pkgs.writers.writePython3Bin "music-opus-py" { doCheck = false; } (builtins.readFile ./scripts/music-opus.py);
  tools = [ pkgs.opus-tools pkgs.ffmpeg-headless pkgs.coreutils ];
  hasCellarrKey = config.sops.secrets ? "lidarr-api/LIDARR_API_KEY";
  package = pkgs.writeShellScriptBin "music-opus" ''
    export OPUSENC=${pkgs.opus-tools}/bin/opusenc
    export FFMPEG=${pkgs.ffmpeg-headless}/bin/ffmpeg
    export FFPROBE=${pkgs.ffmpeg-headless}/bin/ffprobe
    export MUSIC_OPUS_STATE=/var/lib/music-opus
    export MUSIC_MIGRATION_STATE=/var/lib/music-migration
    export CELLARR_URL=http://127.0.0.1:8686
    ${lib.optionalString hasCellarrKey "export CELLARR_KEYFILE=${config.sops.secrets."lidarr-api/LIDARR_API_KEY".path}"}
    export PATH=${lib.makeBinPath tools}:$PATH
    exec ${py}/bin/music-opus-py "$@"
  '';

  datasetScript = pkgs.writeShellScript "music-dataset" ''
    set -u
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.util-linux pkgs.findutils ]}
    ds=${cfg.dataset}
    want=${if active then cfg.stagingMount else libPath}
    if ! ${zfs} list -H -o name "$ds" >/dev/null 2>&1; then
      ${zfs} list -H -o name tank/media >/dev/null 2>&1 || { echo "tank/media missing (tank not unlocked?)" >&2; exit 1; }
      ${zfs} create -o mountpoint="$want" -o recordsize=1M -o atime=off "$ds" || exit 1
      echo "created $ds at $want"
    fi
    cur=$(${zfs} get -H -o value mountpoint "$ds")
    if [ "$cur" != "$want" ]; then
      # Never mount over files or an overlay: the cutover empties the plain directory and unmounts the
      # old-pool overlay first (docs/music-cutover.md). Not an error: a failing unit would make the
      # GitOps switch roll back; the smoke test reports it.
      if [ "$want" = ${libPath} ]; then
        if findmnt -rn -M "$want" >/dev/null || [ -n "$(find "$want" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
          echo "CUTOVER PENDING: $want is mounted or not empty; $ds stays at $cur (docs/music-cutover.md)" >&2
          exit 0
        fi
      fi
      ${zfs} umount "$ds" 2>/dev/null || true
      ${zfs} set mountpoint="$want" "$ds" || { echo "could not set mountpoint $want" >&2; exit 0; }
    fi
    findmnt -rn -M "$want" >/dev/null || ${zfs} mount "$ds" || true
    if findmnt -rn -M "$want" >/dev/null; then
      [ "$(stat -c %u:%g "$want")" = "1000:1001" ] || chown 1000:1001 "$want"
      chmod 0775 "$want"
    fi
  '';
in
{
  options.homelab.music.opus = {
    enable = lib.mkEnableOption "automatic lossless -> Opus conversion of the library" // { default = true; };
    dataset = lib.mkOption { type = lib.types.str; default = "tank/media/music"; };
    stagingMount = lib.mkOption { type = lib.types.str; default = "/mnt/music-new"; description = "Where the dataset is mounted while the migration is active."; };
    workers = lib.mkOption { type = lib.types.int; default = 6; description = "Parallel encoders of the migration transcode."; };
    interval = lib.mkOption { type = lib.types.str; default = "30min"; };
    minAgeMinutes = lib.mkOption { type = lib.types.int; default = 30; description = "Files modified more recently than this are not converted yet."; };
    remapPending = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Navidrome must not purge missing files until the Opus remap script has run (docs/music-cutover.md). Set to false afterwards.";
    };
    package = lib.mkOption { type = lib.types.package; default = package; readOnly = true; internal = true; };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ package ];

    systemd.services.music-dataset = {
      description = "ZFS dataset of the Opus music library (create, mountpoint)";
      wantedBy = [ "multi-user.target" ];
      after = [ "zfs-mount.service" "zfs-load-key-tank.service" ];
      wants = [ "zfs-mount.service" ];
      before = [ "navidrome.service" "slskd.service" "podman-octo.service" "music-opus-convert.service" ];
      restartIfChanged = false;
      stopIfChanged = false;
      unitConfig.RequiresMountsFor = [ "/tank/media" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = datasetScript;
      };
    };

    systemd.services.music-opus-convert = {
      description = "Convert new lossless stereo files of the music library to Opus (in place)";
      after = [ "music-dataset.service" ];
      unitConfig.ConditionPathIsMountPoint = libRoot;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${package}/bin/music-opus inplace ${libRoot} --min-age ${toString cfg.minAgeMinutes} --workers 3";
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUSchedulingPolicy = "batch";
        MemoryMax = "2G";
        StateDirectory = "music-opus";
        TimeoutStartSec = "6h";
      };
    };
    systemd.timers.music-opus-convert = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "20min";
        OnUnitInactiveSec = cfg.interval;
        RandomizedDelaySec = "2min";
      };
    };

    # Snapshots like the rest of tank/media (7 dailies).
    services.sanoid.datasets.${cfg.dataset}.useTemplate = [ "bulk" ];
  };
}
