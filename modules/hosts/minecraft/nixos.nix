# Minecraft servers (inventory.minecraft), applied to Kubernetes by every
# lighthouse (control plane) at boot and on each switch.
#
# A world lives on its node's disk. restic copies it to the repository while
# the server runs; a server that starts on a node without the latest copy
# restores it first (scripts/restore.sh).
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.inventory.minecraft;
  host = config.networking.hostName;
  enabled =
    cfg != null
    && config.nebulis.orbitae.enable
    && config.inventory.hosts.${host}.orbitae.role == "lighthouse";

  namespace = "minecraft";
  worlds = "/persist/save/minecraft";
  managed = {
    "nebulis.io/managed" = "minecraft";
  };

  scripts = lib.genAttrs [ "common.sh" "restore.sh" "backup.sh" ] (
    f: builtins.readFile (./scripts + "/${f}")
  );
  scriptsHash = builtins.hashString "sha256" (builtins.toJSON scripts);

  envVars = lib.mapAttrsToList (name: value: { inherit name value; });

  deployment =
    name: server:
    let
      tool = script: {
        image = cfg.backup.image;
        command = [
          "bash"
          "/scripts/${script}"
        ];
        envFrom = [ { secretRef.name = "backup"; } ];
        env = envVars {
          SERVER = name;
          NODE = server.node;
          EXCLUDE = lib.concatStringsSep " " server.exclude;
          INTERVAL = cfg.backup.interval;
          KEEP = cfg.backup.keep;
          RESTIC_REPOSITORY = cfg.backup.repository;
        };
        volumeMounts = [
          {
            name = "worlds";
            mountPath = "/worlds";
          }
          {
            name = "scripts";
            mountPath = "/scripts";
          }
        ];
      };
    in
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        inherit name namespace;
        labels = managed;
      };
      spec = {
        replicas = 1;
        # Never two servers on one world.
        strategy.type = "Recreate";
        selector.matchLabels.app = name;
        template = {
          metadata = {
            labels.app = name;
            annotations."nebulis.io/scripts" = scriptsHash;
          };
          spec = {
            nodeSelector."kubernetes.io/hostname" = server.node;
            # A Service would otherwise inject variables the image reads.
            enableServiceLinks = false;
            # Saving a large world, then its last backup.
            terminationGracePeriodSeconds = 900;
            initContainers = [
              (tool "restore.sh" // { name = "restore"; })
              (
                tool "backup.sh"
                // {
                  name = "backup";
                  restartPolicy = "Always"; # a sidecar
                }
              )
            ];
            containers = [
              {
                name = "minecraft";
                inherit (server) image;
                env = envVars (server.env // { EULA = "TRUE"; }) ++ [
                  {
                    name = "RCON_PASSWORD";
                    valueFrom.secretKeyRef = {
                      name = "backup";
                      key = "RCON_PASSWORD";
                    };
                  }
                ];
                ports = [ { containerPort = 25565; } ];
                resources = {
                  requests.memory = server.podMemory;
                  limits.memory = server.podMemory;
                };
                startupProbe = {
                  exec.command = [ "mc-health" ];
                  periodSeconds = 10;
                  failureThreshold = 360; # large modpacks take long
                };
                readinessProbe = {
                  exec.command = [ "mc-health" ];
                  periodSeconds = 15;
                };
                volumeMounts = [
                  {
                    name = "worlds";
                    mountPath = "/data";
                    subPath = name;
                  }
                ];
              }
            ];
            volumes = [
              {
                name = "worlds";
                hostPath = {
                  path = worlds;
                  type = "DirectoryOrCreate";
                };
              }
              {
                name = "scripts";
                configMap.name = "backup-scripts";
              }
            ];
          };
        };
      };
    };

  service = name: _: {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      inherit name namespace;
      labels = managed;
    };
    spec = {
      selector.app = name;
      ports = [
        {
          port = 25565;
          targetPort = 25565;
        }
      ];
    };
  };

  manifest = pkgs.writeText "minecraft.json" (
    builtins.toJSON {
      apiVersion = "v1";
      kind = "List";
      items = [
        {
          apiVersion = "v1";
          kind = "ConfigMap";
          metadata = {
            name = "backup-scripts";
            inherit namespace;
            labels = managed;
          };
          data = scripts;
        }
      ]
      ++ lib.mapAttrsToList deployment cfg.servers
      ++ lib.mapAttrsToList service cfg.servers;
    }
  );

  apply = pkgs.writeShellApplication {
    name = "nebulis-minecraft-apply";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.openssl
      pkgs.unstable.kubectl
    ];
    text = ''
      export KUBECONFIG=/etc/kubernetes/admin.conf
      for _ in $(seq 60); do
        kubectl get --raw /readyz >/dev/null 2>&1 && break
        sleep 5
      done
      kubectl create namespace ${namespace} --dry-run=client -o yaml | kubectl apply -f -

      rcon=$(kubectl -n ${namespace} get secret backup --ignore-not-found \
        -o jsonpath='{.data.RCON_PASSWORD}' | base64 -d)
      [ -n "$rcon" ] || rcon=$(openssl rand -hex 16)
      umask 077
      env=$(mktemp)
      trap 'rm -f "$env"' EXIT
      {
        printf 'RESTIC_PASSWORD=%s\n' "$(cat ${config.age.secrets."minecraft-restic-password".path})"
        printf 'RCON_PASSWORD=%s\n' "$rcon"
        ${lib.optionalString cfg.backup.environment "cat ${
          config.age.secrets."minecraft-restic-env".path or ""
        }"}
      } >"$env"
      kubectl -n ${namespace} create secret generic backup --from-env-file="$env" \
        --dry-run=client -o yaml | kubectl apply -f -

      kubectl apply --prune -l nebulis.io/managed=minecraft \
        --prune-allowlist=apps/v1/Deployment --prune-allowlist=core/v1/Service \
        --prune-allowlist=core/v1/ConfigMap -f ${manifest}

      # A pod on a dead node is never confirmed gone, and blocks the server
      # from starting elsewhere: if it has been moved off such a node,
      # forget the old pod.
      ${lib.concatStrings (
        lib.mapAttrsToList (name: server: ''
          for pod in $(kubectl -n ${namespace} get pods -l app=${name} -o json |
            jq -r '.items[] | select(.spec.nodeName != null and .spec.nodeName != "${server.node}") | "\(.metadata.name)/\(.spec.nodeName)"'); do
            ready=$(kubectl get node "''${pod#*/}" \
              -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
            if [ "$ready" != True ]; then
              echo "${name}: ''${pod#*/} is not ready, forgetting its pod"
              kubectl -n ${namespace} delete pod "''${pod%/*}" --force --grace-period=0
            fi
          done
        '') cfg.servers
      )}
    '';
  };
in
{
  config = lib.mkIf enabled {
    assertions = [
      {
        assertion = cfg.eula;
        message = "inventory.minecraft.eula: the Minecraft EULA has to be accepted";
      }
    ]
    ++ lib.mapAttrsToList (name: server: {
      assertion = config.inventory.hosts ? ${server.node};
      message = "inventory.minecraft.servers.${name}.node: no host ${server.node} in the inventory";
    }) cfg.servers;

    age.secrets = {
      "minecraft-restic-password".file = inputs.self + "/secrets/minecraft-restic-password.age";
    }
    // lib.optionalAttrs cfg.backup.environment {
      "minecraft-restic-env".file = inputs.self + "/secrets/minecraft-restic-env.age";
    };

    systemd.services.nebulis-minecraft = {
      description = "Apply the inventory's Minecraft servers to Kubernetes";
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
