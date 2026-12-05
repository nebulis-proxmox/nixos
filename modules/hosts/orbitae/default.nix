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
      endpoint = lib.mkOption {
        type = lib.types.str;
        example = "https://lhs.nebulis.dev";
        description = ''
          URL of the lighthouse API, the only address in the fleet: every
          node enrols, announces and discovers through it, and the installer
          mints join tokens there. With `tunnel`, a Cloudflare tunnel that all
          lighthouses serve (publicly trusted TLS). Without, the seed's own
          address, `https://<ip>:<apiPort>` (TLS from certs/ca-orbitae-tls.crt).
        '';
      };
      tunnel = lib.mkOption {
        default = null;
        description = ''
          The Cloudflare tunnel behind `endpoint`. Every lighthouse runs a
          connector for it, so Cloudflare fails over between them, and the
          lighthouse API port is then only open on the mesh. Its credentials
          are secrets/orbitae-tunnel.json.age (`cloudflared tunnel create`).
        '';
        type = lib.types.nullOr (
          lib.types.submodule {
            options.id = lib.mkOption {
              type = lib.types.str;
              description = "Tunnel UUID.";
            };
          }
        );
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
