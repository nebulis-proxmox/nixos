# Flux, installed on a control plane: NixOS stops here, and what runs on the
# cluster is whatever its own repository (`nebulis.flux.url`) says.
#
# Applied at boot and on each switch. Flux's version is nixpkgs', so it is
# upgraded with the host.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.nebulis.flux;
  flux = pkgs.unstable.fluxcd;

  install = pkgs.runCommand "flux-install.yaml" { } ''
    ${lib.getExe flux} install --export > $out
  '';

  metadata = {
    name = "flux-system";
    namespace = "flux-system";
  };

  sync = pkgs.writeText "flux-sync.json" (
    builtins.toJSON {
      apiVersion = "v1";
      kind = "List";
      items = [
        {
          apiVersion = "source.toolkit.fluxcd.io/v1";
          kind = "GitRepository";
          inherit metadata;
          spec = {
            interval = "1m";
            inherit (cfg) url;
            ref.branch = cfg.branch;
            secretRef.name = "flux-system";
          };
        }
        {
          apiVersion = "kustomize.toolkit.fluxcd.io/v1";
          kind = "Kustomization";
          inherit metadata;
          spec = {
            interval = "10m";
            inherit (cfg) path;
            # What is removed from git is removed from the cluster.
            prune = true;
            sourceRef = {
              kind = "GitRepository";
              name = metadata.name;
            };
            # Files encrypted with sops (see the repository's .sops.yaml).
            decryption = {
              provider = "sops";
              secretRef.name = "sops-age";
            };
          };
        }
      ];
    }
  );

  apply = pkgs.writeShellApplication {
    name = "nebulis-flux-apply";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.unstable.kubectl
    ];
    text = ''
      export KUBECONFIG=/etc/kubernetes/admin.conf
      for _ in $(seq 60); do
        kubectl get --raw /readyz >/dev/null 2>&1 && break
        sleep 5
      done
      kubectl apply --server-side --force-conflicts -f ${install}

      kubectl -n flux-system create secret generic flux-system \
        --from-file=identity=${config.age.secrets."flux-deploy-key".path} \
        --from-file=known_hosts=${./known_hosts} \
        --dry-run=client -o yaml | kubectl apply -f -
      kubectl -n flux-system create secret generic sops-age \
        --from-file=age.agekey=${config.age.secrets."flux-age-key".path} \
        --dry-run=client -o yaml | kubectl apply -f -

      kubectl wait --for=condition=Established --timeout=120s \
        crd/gitrepositories.source.toolkit.fluxcd.io \
        crd/kustomizations.kustomize.toolkit.fluxcd.io
      kubectl apply -f ${sync}
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          config.nebulis.kubernetes.enable && builtins.elem "control-plane" config.nebulis.kubernetes.kind;
        message = "nebulis.flux needs a Kubernetes control plane";
      }
    ];

    age.secrets = {
      "flux-age-key".file = inputs.self + "/secrets/flux-age-key.age";
      "flux-deploy-key".file = inputs.self + "/secrets/flux-deploy-key.age";
    };

    environment.systemPackages = [ flux ];

    systemd.services.nebulis-flux = {
      description = "Install Flux and point it at the repository";
      after = [
        "kubelet.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe apply;
        Restart = "on-failure";
        RestartSec = 30;
      };
    };
  };
}
