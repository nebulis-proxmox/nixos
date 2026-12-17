# A runner microVM of one profile in one slot (nebulis.forgejoRunners). It boots
# before it knows its job: everything per job comes later through /job, the
# slot's directory on the node, ending with the file `go`. It runs that one job
# and powers off.
{
  lib,
  pkgs,
  profile,
  slot,
  ...
}:
let
  n = toString slot;
  mac = "02:00:00:00:00:${lib.fixedWidthString 2 "0" (lib.toHexString (16 + slot))}";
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
    # The VM's card only: matching by type would also take docker's veth pairs.
    matchConfig.MACAddress = mac;
    address = [ "10.200.${n}.2/24" ];
    routes = [ { Gateway = "10.200.${n}.1"; } ];
  };
  services.resolved.enable = false;

  microvm = {
    hypervisor = "cloud-hypervisor";
    inherit (profile) vcpu;
    mem = profile.memory;
    interfaces = [
      {
        type = "tap";
        id = "fjvm${n}";
        inherit mac;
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

  virtualisation.docker = {
    enable = docker;
    # Docker Hub through the node's mirror; docker falls back to the Hub itself.
    daemon.settings.registry-mirrors = [ "http://10.200.255.1:5000" ];
  };

  systemd.services.fj-runner = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ] ++ lib.optional docker "docker.service";
    wants = [ "network-online.target" ];
    path =
      lib.optional docker pkgs.docker
      ++ (with pkgs; [
        bash
        coreutils
        curl
        git
        gnugrep
        gnused
        hostname
        nodejs
        procps
        util-linux
      ]);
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
      until [ -e /job/go ]; do sleep 0.2; done
      cat > config.yml <<CFG
      runner:
        timeout: $(cat /job/timeout)s
      cache:
        enabled: true
        external_server: $(cat /job/cache-url)
        secret_url: file:/job/cache-secret
      ${lib.optionalString docker ''
        container:
          # Job containers get the VM's docker socket, as on GitHub. That is
          # root in this one-job VM.
          docker_host: automount
      ''}CFG
      # Exits at once if another runner already took this job attempt.
      ${pkgs.forgejo-runner}/bin/forgejo-runner -c config.yml one-job \
        --url "$(cat /job/instance)" --uuid "$(cat /job/uuid)" --token-url file:/job/token \
        ${lib.concatMapStringsSep " " (l: "--label ${lib.escapeShellArg l}") profile.labels} \
        --handle "$(cat /job/handle)"
    '';
  };
}
