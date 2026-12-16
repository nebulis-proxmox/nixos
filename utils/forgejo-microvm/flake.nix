# Proof of concept: Forgejo runners in NixOS microVMs (cloud-hypervisor),
# started on demand by controller.py. See README.md.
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
      inherit (nixpkgs) lib;

      # One runner kind per `runs-on` label.
      profiles = {
        vm-small = {
          vcpu = 2;
          mem = 2048;
          docker = false;
          label = "vm-small:host";
        };
        vm-docker = {
          vcpu = 4;
          mem = 4096;
          docker = true;
          label = "vm-docker:docker://alpine:3.22";
        };
      };
      # Concurrent VMs: each slot has its own tap and subnet.
      slots = lib.range 0 1;

      vm =
        profile: slot:
        lib.nixosSystem {
          inherit system;
          specialArgs = { inherit profile slot; };
          modules = [
            microvm.nixosModules.microvm
            ./vm.nix
          ];
        };
    in
    {
      packages.${system}.default = nixpkgs.legacyPackages.${system}.linkFarm "forgejo-runner-vms" (
        lib.concatMap (
          name:
          map (slot: {
            name = "${name}-${toString slot}";
            path = (vm profiles.${name} slot).config.microvm.declaredRunner;
          }) slots
        ) (lib.attrNames profiles)
      );
    };
}
