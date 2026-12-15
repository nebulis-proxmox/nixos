{
  config,
  lib,
  inputs,
  ...
}:
let
  inherit (lib) mkEnableOption mkOption types;
in
{
  options.nebulis.sshPassthrough = {
    enable = mkEnableOption ''
      SSH passthrough: this host's sshd serves git over its own port (22) by
      relaying the `git` user's sessions to the OpenSSH server inside a
      Forgejo (or Gitea) container. Other users keep the host's shell
    '';

    user = mkOption {
      type = types.str;
      default = "git";
      description = ''
        The user git clients connect as. It exists on this host only to be
        matched by sshd (no shell access, no password), and is also the user
        the relay logs in as inside the container.
      '';
    };

    upstream = {
      host = mkOption {
        type = types.str;
        example = "10.112.0.22";
        description = ''
          Where the container's SSH server is reachable from this host: the
          cluster IP of its Service, which every node can reach.
        '';
      };
      port = mkOption {
        type = types.port;
        default = 2222;
        description = "Port of the container's SSH server.";
      };
    };

    identityFile = mkOption {
      type = types.str;
      default = config.age.secrets."ssh-passthrough-key".path;
      defaultText = lib.literalExpression ''config.age.secrets."ssh-passthrough-key".path'';
      description = ''
        Private key the relay logs in to the container with. Its public half
        must be authorized for the container's `git` user (the Forgejo
        manifests do that); the secret is secrets/ssh-passthrough-key.age.
      '';
    };

    secretFile = mkOption {
      type = types.path;
      default = inputs.self + "/secrets/ssh-passthrough-key.age";
      description = "The agenix file holding `identityFile`.";
    };

    appPath = mkOption {
      type = types.str;
      default = "/app/gitea/gitea";
      description = "Where the Forgejo binary is inside the container.";
    };

    configPath = mkOption {
      type = types.str;
      default = "/data/gitea/conf/app.ini";
      description = "Forgejo's app.ini inside the container.";
    };

    commandPaths = mkOption {
      type = types.listOf types.str;
      default = [
        "/app/gitea/gitea"
        "/usr/local/bin/gitea"
        "/usr/local/bin/forgejo"
      ];
      description = ''
        Forgejo writes the path of its binary into every key it hands out
        (`command="<path> serv key-N"`), and sshd runs that command here: the
        relay is put at each of these paths, so it runs the command in the
        container instead.
      '';
    };
  };
}
