# Proof of concept: one Forgejo runner per NixOS microVM (cloud-hypervisor).
# Build with `nix build ./utils/forgejo-microvm`, start with run.sh next to it.
{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    microvm = {
      url = "github:astro/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { self, nixpkgs, microvm }:
    let
      system = "x86_64-linux";
    in
    {
      nixosConfigurations.runner = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          microvm.nixosModules.microvm
          ./vm.nix
        ];
      };
      packages.${system}.default = self.nixosConfigurations.runner.config.microvm.declaredRunner;
    };
}
