# Unfree packages allowed, by name. Modules add to the list (files.nix adds sftpgo).
{ config, lib, ... }:
{
  options.homelab.unfreePackages = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
  };
  config = {
    nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) config.homelab.unfreePackages;
    homelab.unfreePackages = [ "claude-code" ];
  };
}
