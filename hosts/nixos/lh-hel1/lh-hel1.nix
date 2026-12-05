{
  inputs,
  ...
}:
{
  imports = [
    inputs.self.nixosModules.nebulis
  ];
  config = {
    networking.hostName = "lh-hel1";
    system.stateVersion = "26.05";

    nebulis = {
      shared.base.enable = true;
      # Role and peers come from the inventory and the mesh.
      orbitae.enable = true;

      disks = {
        enable = true;
        grub = true;
        brtfs = {
          enable = true;
          storage = {
            enable = true;
            disks.sda = {
              boot.enable = true;
              swap.enable = false;
            };
          };
        };
      };
    };
  };
}
