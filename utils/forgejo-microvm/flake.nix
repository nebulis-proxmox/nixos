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

      # Stand-in for GitHub's ubuntu-latest: Ubuntu with the common tools of
      # GitHub's runners (also used in Forgejo's documentation).
      ubuntuImage = "ghcr.io/catthehacker/ubuntu:act-latest";

      # Runner kinds. A job's `runs-on` picks the one declaring that label.
      profiles = {
        vm-small = {
          vcpu = 2;
          mem = 2048;
          images = [ ]; # no docker: jobs run in the VM
          labels = [ "vm-small:host" ];
        };
        vm-docker = {
          vcpu = 4;
          mem = 4096;
          images = [ ubuntuImage ]; # preloaded on the VM's docker disk
          labels = [
            "ubuntu-latest:docker://${ubuntuImage}"
            "docker:docker://${ubuntuImage}"
          ];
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
        [
          {
            # What the controller needs to know about each profile.
            name = "profiles.json";
            path = nixpkgs.legacyPackages.${system}.writeText "profiles.json" (
              builtins.toJSON (
                lib.mapAttrs (_: p: {
                  inherit (p) images;
                  labels = map (l: lib.head (lib.splitString ":" l)) p.labels;
                }) profiles
              )
            );
          }
        ]
        ++ [
          # Run by the controller on the node: cache servers and image mirror.
          {
            name = "forgejo-runner";
            path = nixpkgs.legacyPackages.${system}.forgejo-runner;
          }
          {
            name = "registry";
            path = nixpkgs.legacyPackages.${system}.distribution;
          }
        ]
        ++ lib.concatMap (
          name:
          map (slot: {
            name = "${name}-${toString slot}";
            path = (vm profiles.${name} slot).config.microvm.declaredRunner;
          }) slots
        ) (lib.attrNames profiles)
      );
    };
}
