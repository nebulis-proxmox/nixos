{ lib, ... }:
let
  inherit (lib) mkEnableOption mkOption types;
in
{
  options.nebulis.flux = {
    enable = mkEnableOption "Flux, applying the manifests of a git repository to this cluster";
    url = mkOption {
      type = types.str;
      default = "ssh://git@github.com/nebulis-proxmox/kubernetes";
      description = ''
        Repository Flux follows, over SSH with the deploy key in
        secrets/flux-deploy-key.age. Its host keys are in known_hosts, next
        to this file (GitHub's).
      '';
    };
    branch = mkOption {
      type = types.str;
      default = "main";
      description = "Branch Flux follows.";
    };
    path = mkOption {
      type = types.str;
      default = "./";
      description = "Directory of the repository whose kustomization is applied.";
    };
  };
}
