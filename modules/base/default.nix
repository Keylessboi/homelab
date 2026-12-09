{ ... }:
{
  imports = [
    ./nix.nix
    ./networking.nix
    ./users.nix
    ./ssh.nix
    ./doppler.nix
    ./zfs.nix
    ./tailscale.nix
    ./caddy.nix
    ./monitoring.nix
  ];
}
