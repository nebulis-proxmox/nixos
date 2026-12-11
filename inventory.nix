{
  config,
  lib,
  ...
}:
let
  nwmqpaMain = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGDdnrldIg416flniTapS18pv/IRwy6y03D+QmjF9euv";
  host = role: {
    users.enableUsers = [ "nwmqpa" ];
    rootSshKeys = [ nwmqpaMain ];
    orbitae.role = role;
  };
in
{
  # The only address in the fleet: the lighthouse endpoint. Everything else
  # (mesh IPs, the other lighthouses, etcd members, Kubernetes API backends)
  # is discovered through the orbitae mesh.
  #
  # A Cloudflare tunnel that every lighthouse serves (README.md).
  config.inventory.orbitae = {
    seed = "bm01-fsn1";
    endpoint = "https://lhs.nebulis.dev";
    tunnel.id = "2967a336-6baa-4d11-8f53-120a4b214e04";
  };

  # Optional restic backups of the control plane, off these hosts (README.md).
  # config.inventory.backup = {
  #   repository = "s3:https://<endpoint>/<bucket>/nebulis";
  #   environment = true; # credentials in secrets/restic-env.age
  # };

  # Minecraft servers, backed up with restic and movable between nodes
  # (README.md).
  # config.inventory.minecraft = {
  #   eula = true; # https://aka.ms/MinecraftEULA
  #   backup = {
  #     repository = "s3:https://<endpoint>/<bucket>/minecraft";
  #     environment = true; # credentials in secrets/minecraft-restic-env.age
  #   };
  #   servers.gtnh = {
  #     node = "bm01-fsn1"; # change it and deploy the lighthouses to move the server
  #     image = "docker.io/itzg/minecraft-server:java25";
  #     env = {
  #       TYPE = "GTNH";
  #       GTNH_PACK_VERSION = "2.9.2"; # the version the world runs on
  #       MEMORY = "16G";
  #     };
  #     podMemory = "20Gi";
  #   };
  # };

  config.inventory.hosts = {
    # For now the only node: lighthouse, control plane and worker.
    bm01-fsn1 = host "lighthouse";
  };
}
