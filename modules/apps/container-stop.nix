# Containers whose main process cannot stop cleanly on SIGTERM. On every deploy or image update systemd stops
# them; they ignore SIGTERM (node/python as PID 1), crash on it (bun segfaults, exit 139) or sit paused, so podman
# or systemd kills them (exit 137, 143 or SIGKILL). That is a normal stop, but systemd recorded it as
# "Failed with result 'exit-code'" and the log watcher filed "unit entered failed state" for each deploy
# (D-20261215-4). A real crash while running still restarts the unit (Restart=always from the OCI module).
{ lib, ... }:
let
  names = [ "lucida-solver" "bgutil-provider" "octo-sonic" "authentik-worker" "notesnook-monograph" ];
in
{
  systemd.services = lib.genAttrs (map (n: "podman-${n}") names) (_: {
    serviceConfig.SuccessExitStatus = "137 139 143 SIGKILL SIGTERM";
  });
}
