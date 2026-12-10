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
