{
  lib,
  ...
}:
{
  options = {
    inventory.orbitae = {
      seed = lib.mkOption {
        type = lib.types.str;
        description = ''
          The first lighthouse: it bootstraps the orbitae etcd, mints its own
          join token and runs `kubeadm init`. Every other node finds the rest
          of the fleet through it.
        '';
      };
      seedAddress = lib.mkOption {
        type = lib.types.str;
        description = ''
          Public address of the seed's lighthouse API: the only static address
          in the fleet. In production, a load-balanced endpoint in front of all
          lighthouses.
        '';
      };
      apiPort = lib.mkOption {
        type = lib.types.port;
        default = 8443;
        description = "Lighthouse API port (TLS).";
      };
    };

    inventory.hosts = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.orbitae.role = lib.mkOption {
            type = lib.types.enum [
              "lighthouse"
              "worker"
            ];
            default = "worker";
            description = ''
              lighthouse: lighthouse API, orbitae etcd member, relay hub and
              Kubernetes control plane. worker: mesh agent and Kubernetes worker.
            '';
          };
        }
      );
    };

    nebulis.orbitae = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Join the orbitae mesh with the role the inventory gives this host.
        '';
      };
      podSubnet = lib.mkOption {
        type = lib.types.str;
        default = "10.244.0.0/16";
        description = "Pod network the lighthouses relay for (Kubernetes).";
      };
      serviceSubnet = lib.mkOption {
        type = lib.types.str;
        # Not kubeadm's 10.96.0.0/12: it contains the mesh (10.100.0.0/16).
        default = "10.112.0.0/16";
        description = "Kubernetes service network.";
      };
    };
  };
}
