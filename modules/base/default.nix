{ ... }:
{
  imports = [
    ./nix.nix
    ./networking.nix
    ./users.nix
    ./ssh.nix
    ./sops.nix
    ./zfs.nix
    ./tailscale.nix
    ./caddy.nix
    ./monitoring.nix
  ];
}
