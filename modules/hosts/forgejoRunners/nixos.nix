# Forgejo runners: a controller (controller.py) boots microVMs
# (modules/guests/forgejo-runner.nix) for queued jobs, keeps the idle ones
# waiting, and runs one actions cache server per organisation or user and a Docker Hub
# mirror, all as transient units.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.nebulis.forgejoRunners;

  # Every VM needs its own tap and subnet: a range of slots per profile.
  slotted =
    lib.foldl'
      (
        acc: name:
        let
          p = cfg.profiles.${name};
        in
        {
          next = acc.next + p.max;
          profiles = acc.profiles // {
            ${name} = p // {
              slots = lib.range acc.next (acc.next + p.max - 1);
            };
          };
        }
      )
      {
        next = 0;
        profiles = { };
      }
      (lib.attrNames cfg.profiles);

  vm =
    profile: slot:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      specialArgs = { inherit profile slot; };
      modules = [
        inputs.microvm.nixosModules.microvm
        ../../guests/forgejo-runner.nix
      ];
    }).config.microvm.declaredRunner;

  settings = (pkgs.formats.json { }).generate "forgejo-runners.json" {
    inherit (cfg) jobTimeout dataDir;
    inherit (cfg.forgejo) namespace service podSelector;
    forgejoRunner = lib.getExe pkgs.forgejo-runner;
    registry = lib.getExe' pkgs.distribution "registry";
    profiles = lib.mapAttrs (_: p: {
      inherit (p) images idle max;
      labels = map (l: lib.head (lib.splitString ":" l)) p.labels;
      vms = lib.listToAttrs (map (slot: lib.nameValuePair (toString slot) "${vm p slot}") p.slots);
    }) slotted.profiles;
  };

  # The VMs reach the node's services; nftables rules of the controller decide
  # which ports, but only an accept here gets past the firewall's refusal.
  rule = "nixos-fw -i fjvm+ -d 10.200.255.1 -p tcp -j nixos-fw-accept";
in
{
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = slotted.next <= 200;
        message = "nebulis.forgejoRunners: at most 200 VMs across profiles.";
      }
      {
        assertion = lib.all (p: p.idle <= p.max) (lib.attrValues cfg.profiles);
        message = "nebulis.forgejoRunners: a profile's idle must not exceed its max.";
      }
    ];

    networking.firewall.extraCommands = "iptables -A ${rule}";
    networking.firewall.extraStopCommands = "iptables -D ${rule} || true";
    boot.kernel.sysctl."net.ipv4.ip_forward" = lib.mkDefault 1;

    systemd.services.nebulis-forgejo-runners = {
      description = "Forgejo runner microVMs";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [
        pkgs.coreutils
        pkgs.iproute2
        pkgs.nftables
        pkgs.unstable.kubectl
        config.systemd.package
      ];
      environment = {
        KUBECONFIG = cfg.kubeconfig;
        SETTINGS = settings;
        TOKEN_FILE = cfg.tokenFile;
      };
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.python3} -I ${./controller.py}";
        Restart = "always";
        RestartSec = 10;
        StateDirectory = "forgejo-runners";
        StateDirectoryMode = "0700";
        # The VMs are units of their own: they outlive a restart and finish
        # their jobs.
        KillMode = "process";
      };
    };
  };
}
