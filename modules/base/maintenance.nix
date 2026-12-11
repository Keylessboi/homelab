# One shared definition of the nightly maintenance window (server local time). Anything that may
# restart services, profile a live process, reboot or do other heavy work (agent jobs such as
# leakwatch profiling, automatic updates) runs inside it and, as always, never while the owner is
# gaming. Check with `homelab-maintenance-window` (exit 0 = inside the window, 1 = outside; `--quiet`
# for scripts; prints the window and the time left or until the next start).
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.maintenance;
  window = pkgs.writeShellScriptBin "homelab-maintenance-window" ''
    set -u
    start=${lib.escapeShellArg cfg.window.start}; end=${lib.escapeShellArg cfg.window.end}
    mins() { local h=''${1%%:*} m=''${1##*:}; echo $(( 10#$h * 60 + 10#$m )); }
    s=$(mins "$start"); e=$(mins "$end"); n=$(mins "$(date +%H:%M)")
    if (( s <= e )); then (( n >= s && n < e )) && in=1 || in=0; else (( n >= s || n < e )) && in=1 || in=0; fi
    if [ "''${1:-}" != --quiet ]; then
      if [ $in = 1 ]; then echo "inside the maintenance window $start-$end ($(date +%Z)), $(( ( (e - n + 1440) % 1440 ) )) min left"
      else echo "outside the maintenance window $start-$end ($(date +%Z)), next start in $(( ( (s - n + 1440) % 1440 ) )) min"; fi
    fi
    [ $in = 1 ]
  '';
in
{
  options.homelab.maintenance.window = {
    start = lib.mkOption {
      type = lib.types.strMatching "([01][0-9]|2[0-3]):[0-5][0-9]";
      default = "01:00";
      description = "Start of the nightly maintenance window, HH:MM server local time.";
    };
    end = lib.mkOption {
      type = lib.types.strMatching "([01][0-9]|2[0-3]):[0-5][0-9]";
      default = "05:00";
      description = "End of the nightly maintenance window, HH:MM server local time (may be before start: crosses midnight).";
    };
  };

  config.environment.systemPackages = [ window ];
}
