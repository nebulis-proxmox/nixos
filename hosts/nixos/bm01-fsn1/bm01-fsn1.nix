# Hetzner dedicated server in Falkenstein (formerly pve.nebulis.dev):
# Ryzen 9 5950X, 128 GB, six NVMe disks. For now the whole fleet.
{
  config,
  inputs,
  ...
}:
let
  disk = id: "/dev/disk/by-id/nvme-${id}";
in
{
  imports = [
    inputs.self.nixosModules.nebulis
  ];
  config = {
    networking.hostName = "bm01-fsn1";
    system.stateVersion = "26.05";

    age.secrets."forgejo-runners-token".file = inputs.self + "/secrets/forgejo-runners-token.age";

    nebulis = {
      shared.base.enable = true;
      # Role and peers come from the inventory and the mesh.
      orbitae.enable = true;
      # Applications come from nebulis-proxmox/kubernetes.
      flux.enable = true;
      # git over SSH on port 22, for Forgejo (apps/forgejo in the kubernetes
      # repository): the address is the cluster IP of its forgejo-ssh Service.
      sshPassthrough = {
        enable = true;
        upstream.host = "10.112.0.22";
      };

      # Forgejo Actions runners in microVMs.
      forgejoRunners = {
        enable = true;
        tokenFile = config.age.secrets."forgejo-runners-token".path;
      };

      disks = {
        enable = true;
        btrfsRaid = {
          enable = true;
          # 2 x 3.84 TB Micron 7300: 3.84 TB usable
          system = [
            (disk "Micron_7300_MTFDHBE3T8TDF_213130CBFA3F")
            (disk "Micron_7300_MTFDHBE3T8TDF_213130CC00A9")
          ];
          # 4 x 1.92 TB Samsung PM9A3 and PM983: 3.84 TB usable
          data = [
            (disk "SAMSUNG_MZQL21T9HCJR-00A07_S64GNE0T106127")
            (disk "SAMSUNG_MZQL21T9HCJR-00A07_S64GNE0T106130")
            (disk "SAMSUNG_MZQLB1T9HAJR-00007_S439NA0N600285")
            (disk "SAMSUNG_MZQLB1T9HAJR-00007_S439NC0R307875")
          ];
        };
      };
    };
  };
}
