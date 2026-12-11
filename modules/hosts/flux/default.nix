{ lib, ... }:
let
  inherit (lib) mkEnableOption mkOption types;
in
{
  options.nebulis.flux = {
    enable = mkEnableOption "Flux, applying the manifests of a git repository to this cluster";
    url = mkOption {
      type = types.str;
      default = "https://github.com/nebulis-proxmox/nixos";
      description = "Repository Flux follows. It has to be readable without credentials.";
    };
    branch = mkOption {
      type = types.str;
      default = "main";
      description = "Branch Flux follows.";
    };
    path = mkOption {
      type = types.str;
      default = "./k8s";
      description = "Directory of the repository whose kustomization is applied.";
    };
  };
}
