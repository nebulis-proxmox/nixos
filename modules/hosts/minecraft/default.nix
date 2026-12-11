{ lib, ... }:
let
  inherit (lib) mkOption types;
in
{
  options.inventory.minecraft = mkOption {
    default = null;
    description = ''
      Minecraft servers on Kubernetes, each backed up with restic while it
      runs. A server moved to another node (`node`, then deploy the
      lighthouses) comes back there from its latest backup (README.md).
    '';
    type = types.nullOr (
      types.submodule {
        options = {
          eula = mkOption {
            type = types.bool;
            default = false;
            description = "Accept the Minecraft EULA (https://aka.ms/MinecraftEULA).";
          };
          backup = {
            repository = mkOption {
              type = types.str;
              example = "s3:https://s3.eu-central-1.amazonaws.com/bucket/minecraft";
              description = ''
                restic repository for the worlds, encrypted with
                secrets/minecraft-restic-password.age. Every node running a
                server can read it: don't share it with inventory.backup.
              '';
            };
            environment = mkOption {
              type = types.bool;
              default = false;
              description = ''
                The repository needs credentials:
                secrets/minecraft-restic-env.age holds them as
                NAME=value lines, unquoted (AWS_ACCESS_KEY_ID=...).
              '';
            };
            interval = mkOption {
              type = types.str;
              default = "15m";
              description = "Time between backups: what a dead node can lose.";
            };
            keep = mkOption {
              type = types.str;
              default = "--keep-last 96 --keep-hourly 48 --keep-daily 14";
              description = "`restic forget` retention policy, per server.";
            };
            image = mkOption {
              type = types.str;
              default = "docker.io/itzg/mc-backup@sha256:f747199d54adeaf508b42ec9f47d08427b9259186a4732c6b10f93821bfdf5a3";
              description = "Image providing restic, rcon-cli, jq and bash.";
            };
          };
          servers = mkOption {
            default = { };
            description = "The servers, by name.";
            type = types.attrsOf (
              types.submodule {
                options = {
                  node = mkOption {
                    type = types.str;
                    description = "Inventory host the server runs on.";
                  };
                  image = mkOption {
                    type = types.str;
                    default = "docker.io/itzg/minecraft-server:java17";
                    description = "Server image.";
                  };
                  env = mkOption {
                    type = types.attrsOf types.str;
                    default = { };
                    example = {
                      TYPE = "GTNH";
                      GTNH_PACK_VERSION = "2.9.2";
                      MEMORY = "16G";
                    };
                    description = ''
                      itzg/minecraft-server settings. Pin the version (VERSION,
                      or the modpack's own, like GTNH_PACK_VERSION): a restored
                      world must not start on a newer release by surprise.
                    '';
                  };
                  podMemory = mkOption {
                    type = types.str;
                    example = "20Gi";
                    description = "Memory reserved for the pod: the heap (MEMORY) plus headroom.";
                  };
                  exclude = mkOption {
                    type = types.listOf types.str;
                    default = [
                      "logs"
                      "backups"
                    ];
                    description = "Directories of /data left out of backups (and so not restored).";
                  };
                };
              }
            );
          };
        };
      }
    );
  };
}
