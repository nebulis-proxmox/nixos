# A runner VM of one profile in one slot. Everything per job comes from /job,
# the slot's directory on the node: instance, uuid, token, handle, timeout.
{ lib, pkgs, profile, slot, ... }:
let
  n = toString slot;
  docker = profile.images != [ ];
in
{
  system.stateVersion = "26.05";
  networking = {
    hostName = "fj-runner";
    useNetworkd = true;
    useDHCP = false;
    firewall.enable = false;
    nameservers = [ "1.1.1.1" ];
  };
  systemd.network.networks."10-uplink" = {
    matchConfig.Type = "ether";
    address = [ "10.200.${n}.2/24" ];
    routes = [ { Gateway = "10.200.${n}.1"; } ];
  };
  services.resolved.enable = false;

  microvm = {
    hypervisor = "cloud-hypervisor";
    inherit (profile) vcpu mem;
    interfaces = [
      {
        type = "tap";
        id = "fjvm${n}";
        mac = "02:00:00:00:00:1${n}";
      }
    ];
    # Relative paths: the controller starts each VM in its slot's directory.
    shares = [
      {
        proto = "virtiofs";
        tag = "job";
        source = "job";
        mountPoint = "/job";
      }
    ];
    volumes = lib.optional docker {
      image = "scratch.img";
      mountPoint = "/var/lib/docker";
      size = 20480; # sparse; the controller puts a copy of the preloaded disk here
    };
  };

  virtualisation.docker.enable = docker;

  systemd.services.fj-runner = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ] ++ lib.optional docker "docker.service";
    wants = [ "network-online.target" ];
    path = lib.optional docker pkgs.docker ++ (with pkgs; [ bash coreutils curl git gnugrep gnused hostname nodejs procps util-linux ]);
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "fj-runner";
      WorkingDirectory = "/var/lib/fj-runner";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
      ExecStopPost = "${pkgs.systemd}/bin/systemctl --no-block poweroff";
    };
    script = ''
      # Warm-up run: fill the docker disk, which the controller then keeps.
      if [ -e /job/prepare ]; then
        for image in ${lib.escapeShellArgs profile.images}; do docker pull --quiet "$image"; done
        touch /job/prepared
        exit 0
      fi
      cat > config.yml <<CFG
      runner:
        timeout: $(cat /job/timeout)s
      container:
        network: host
      CFG
      # Exits at once if another runner already took this job attempt.
      ${pkgs.forgejo-runner}/bin/forgejo-runner -c config.yml one-job \
        --url "$(cat /job/instance)" --uuid "$(cat /job/uuid)" --token-url file:/job/token \
        ${lib.concatMapStringsSep " " (l: "--label ${lib.escapeShellArg l}") profile.labels} \
        --handle "$(cat /job/handle)"
    '';
  };
}
