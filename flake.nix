{
  description = "Home server: awesomemediaserver (NixOS, ZFS)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Network-namespace VPN confinement (no inputs of its own).
    vpn-confinement.url = "github:Maroka-chan/VPN-Confinement";

    # Free Claude Code proxy (modules/apps/free-claude-code.nix), built from its uv.lock. Pinned to a commit on
    # purpose: it holds provider API keys, so it only moves when someone changes this rev.
    fcc-src = {
      url = "github:Alishahryar1/free-claude-code/7ac42fb426c2a488036ff965f074b70a1710ab79";
      flake = false;
    };
    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.uv2nix.follows = "uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      disko,
      sops-nix,
      vpn-confinement,
      ...
    }@inputs:
    {
      # Minimal, safe system: hosts + modules/base only (no apps, no secrets, no VPN). Install
      # this first, then switch to the full configuration below once it has booted and tank is
      # unlocked (docs/install.md, "Headless install").
      nixosConfigurations.awesomemediaserver-base = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = { inherit inputs; };
        modules = [
          disko.nixosModules.disko
          sops-nix.nixosModules.sops
          ./hosts/awesomemediaserver
        ];
      };

      nixosConfigurations.awesomemediaserver = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = { inherit inputs; };
        modules = [
          disko.nixosModules.disko
          sops-nix.nixosModules.sops
          vpn-confinement.nixosModules.default
          ./hosts/awesomemediaserver
          ./modules/apps
        ];
      };
    };
}
