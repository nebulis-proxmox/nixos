{ config, lib, pkgs, ... }:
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
    address = [ "10.200.0.2/24" ];
    routes = [ { Gateway = "10.200.0.1"; } ];
  };
  services.resolved.enable = false;

  microvm = {
    hypervisor = "cloud-hypervisor";
    vcpu = 4;
    mem = 4096;
    interfaces = [
      {
        type = "tap";
        id = "fjvm0";
        mac = "02:00:00:00:00:02";
      }
    ];
    shares = [
      {
        # Per-run directory on the host: instance, name, secret.
        proto = "virtiofs";
        tag = "job";
        source = "/run/fjvm/job";
        mountPoint = "/job";
      }
    ];
    volumes = [
      {
        image = "/var/lib/fjvm/scratch.img";
        mountPoint = "/var/lib/docker";
        size = 8192;
      }
    ];
  };

  virtualisation.docker.enable = true;
  environment.systemPackages = [ pkgs.git pkgs.nodejs pkgs.curl ];

  systemd.services.fj-runner = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "docker.service" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.docker pkgs.git pkgs.nodejs pkgs.coreutils pkgs.bash pkgs.curl pkgs.procps pkgs.hostname pkgs.util-linux pkgs.gnugrep pkgs.gnused ];
    serviceConfig = {
      WorkingDirectory = "/var/lib/fj-runner";
      StateDirectory = "fj-runner";
      Type = "oneshot";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
      ExecStopPost = "${pkgs.systemd}/bin/systemctl --no-block poweroff";
    };
    script = ''
      date +%s.%N > /job/vm-started || true
      instance=$(cat /job/instance); name=$(cat /job/name); secret=$(cat /job/secret)
      cat > config.yml <<CFG
      log:
        level: debug
      runner:
        file: .runner
        capacity: 1
        labels: ["vm-host:host", "vm-docker:docker://alpine:3.22"]
      container:
        network: host
      CFG
      ${pkgs.forgejo-runner}/bin/forgejo-runner -c config.yml create-runner-file \
        --instance "$instance" --name "$name" --secret "$secret"
      ${pkgs.forgejo-runner}/bin/forgejo-runner -c config.yml one-job --wait
    '';
  };
}
