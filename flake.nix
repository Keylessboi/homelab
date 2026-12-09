{
  description = "Home server: awesomemediaserver (NixOS, ZFS)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    disko = {
      url = "github:nix-community/disko";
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
      vpn-confinement,
      ...
    }@inputs:
    {
      nixosConfigurations.awesomemediaserver = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = { inherit inputs; };
        modules = [
          disko.nixosModules.disko
          vpn-confinement.nixosModules.default
          ./hosts/awesomemediaserver
          ./modules/apps
        ];
      };
    };
}
