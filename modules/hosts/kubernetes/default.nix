{
  lib,
  pkgs,
  ...
}:
{
  options.nebulis.kubernetes = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        enable kubernetes host module
      '';
    };
    kind = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "control-plane"
          "worker"
        ]
      );
      default = [ "control-plane" ];
      description = ''
        kind of kubernetes node
      '';
    };
    mode = lib.mkOption {
      type = lib.types.enum [
        "lan"
        "tailscale"
        "orbitae"
      ];
      default = "lan";
      description = ''
        networking mode for kubernetes cluster communication. orbitae: node
        IPs are orbitae mesh IPs (wg0), and every node reaches the API through
        a local proxy over all control planes it discovers on the mesh.
      '';
    };
    tailscaleApiServerSvc = lib.mkOption {
      type = lib.types.str;
      default = "k8s";
      description = ''
        tailscale service name for kubernetes api server - used if mode is tailscale
      '';
    };
    apiServerHost = lib.mkOption {
      type = lib.types.str or lib.types.null;
      default = null;
      description = ''
        hostname for kubernetes api server
      '';
    };
    kubernetesVersion = lib.mkOption {
      type = lib.types.str;
      default = pkgs.unstable.kubernetes.version;
      defaultText = lib.literalExpression "pkgs.unstable.kubernetes.version";
      description = ''
        version of kubernetes to install
      '';
    };
    autoUpgrade = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        After a switch that changes the Kubernetes version, upgrade this
        node with kubeadm (`kubeadm-upgrade.service`): control planes first,
        workers wait for them. One minor version at a time.
      '';
    };
    apiServerPort = lib.mkOption {
      type = lib.types.int;
      default = 6443;
      description = ''
        port for kubernetes api server
      '';
    };
    calicoVersion = lib.mkOption {
      type = lib.types.str;
      default = "v3.31.3";
      description = ''
        version of calico to use for pod networking
      '';
    };
    bootstrap = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        orbitae mode: this control plane runs `kubeadm init` when no API
        answers. The others only join (they wait for the API).
      '';
    };
    bootstrapMarker = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        orbitae mode, control planes: decide at boot instead. A control plane
        runs `kubeadm init` if this file exists, and joins otherwise (the
        installer writes it only when no fleet exists).
      '';
    };
    podSubnet = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "pod network (kubeadm networking.podSubnet)";
    };
    serviceSubnet = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "service network (kubeadm networking.serviceSubnet)";
    };
    apiProxyPort = lib.mkOption {
      type = lib.types.port;
      default = 6444;
      description = "orbitae mode: local API proxy port (127.0.0.1), the controlPlaneEndpoint";
    };
    orbitaeLighthouse = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "orbitae mode: lighthouse URL to discover control planes from (`orbitae peers`)";
    };
    flannelVersion = lib.mkOption {
      type = lib.types.str;
      default = "v0.28.11";
      description = "orbitae mode: flannel release (VXLAN over wg0)";
    };
    flannelHash = lib.mkOption {
      type = lib.types.str;
      default = "sha256-vJ5UYsjQnuedW/Kc79njGm2hCfvevDWMypV9TqAygTM=";
    };
    nodeIndex = lib.mkOption {
      type = lib.types.int;
      default = 0;
      description = ''
        index of the node, used for generating IPPools configuration
      '';
    };
  };
}
