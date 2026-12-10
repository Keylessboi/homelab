{ ... }:
{
  imports = [
    ./nix.nix
    ./boot.nix
    ./networking.nix
    ./users.nix
    ./ssh.nix
    ./secrets.nix
    ./zfs.nix
    ./tailscale.nix
    ./caddy.nix
    ./monitoring.nix
  ];
}
