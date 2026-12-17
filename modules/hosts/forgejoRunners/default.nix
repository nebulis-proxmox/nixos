{ config, lib, ... }:
let
  inherit (lib) mkEnableOption mkOption types;
  ubuntu = "ghcr.io/catthehacker/ubuntu:act-latest";

  profile = types.submodule {
    options = {
      vcpu = mkOption {
        type = types.ints.positive;
        description = "Virtual CPUs of one VM.";
      };
      memory = mkOption {
        type = types.ints.positive;
        description = "Memory of one VM, in MiB.";
      };
      labels = mkOption {
        type = types.nonEmptyListOf types.str;
        example = [ "ubuntu-latest:docker://node:lts" ];
        description = "Runner labels (`name:host` or `name:docker://image`) a job's `runs-on` picks.";
      };
      images = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Images preloaded on the VM's docker disk; empty for a VM without docker.";
      };
      idle = mkOption {
        type = types.ints.unsigned;
        default = 0;
        description = "VMs kept booted and waiting for a job (within `max`).";
      };
      max = mkOption {
        type = types.ints.positive;
        description = "Most VMs of this profile at once, idle ones included.";
      };
    };
  };
in
{
  options.nebulis.forgejoRunners = {
    enable = mkEnableOption ''
      Forgejo Actions runners in microVMs, one VM per job, for every
      organisation of the Forgejo instance running in this host's cluster,
      with an actions cache per organisation and a Docker Hub mirror
    '';

    tokenFile = mkOption {
      type = types.str;
      description = ''
        File with a Forgejo API token of a site administrator, with the scopes
        read:admin (organisations, queued jobs) and write:organization
        (registering runners).
      '';
    };

    profiles = mkOption {
      type = types.attrsOf profile;
      description = "Kinds of runner VM.";
    };

    jobTimeout = mkOption {
      type = types.ints.positive;
      default = 3600;
      description = "Seconds after which a job is stopped.";
    };

    dataDir = mkOption {
      type = types.str;
      default = "/persist/save/apps/forgejo-runners";
      description = "Caches, their secrets and the image mirror.";
    };

    kubeconfig = mkOption {
      type = types.str;
      default = "/etc/kubernetes/admin.conf";
      description = "To find Forgejo's Service and pod.";
    };

    forgejo = {
      namespace = mkOption {
        type = types.str;
        default = "apps";
      };
      service = mkOption {
        type = types.str;
        default = "forgejo";
        description = "Service whose port 3000 serves Forgejo's web and API.";
      };
      podSelector = mkOption {
        type = types.str;
        default = "app=forgejo";
      };
    };
  };

  config.nebulis.forgejoRunners.profiles = lib.mkDefault {
    ubuntu-latest = {
      vcpu = 2;
      memory = 4096;
      labels = [
        "ubuntu-latest:docker://${ubuntu}"
        "docker:docker://${ubuntu}"
      ];
      images = [ ubuntu ];
      idle = 1;
      max = 3;
    };
    vm-small = {
      vcpu = 2;
      memory = 2048;
      labels = [ "vm-small:host" ];
      max = 2;
    };
  };
}
