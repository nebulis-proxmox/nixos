# SSH passthrough for git: port 22 of this host serves git for Forgejo running
# in the cluster, while every other user still gets this host's sshd.
#
# Why not point the port at Forgejo's built-in SSH server: it authenticates the
# key of whoever connects, and sshd never has it. Instead sshd does the
# authentication, like it does for any user, but asks Forgejo for the keys
# (`forgejo keys`, AuthorizedKeysCommand) and runs the forced commands Forgejo
# attached to them (`forgejo serv key-N`) in the container. Both go through an
# SSH connection to the container's own OpenSSH server, with a key of their own.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nebulis.sshPassthrough;

  relay =
    mode:
    pkgs.writeShellApplication {
      name = "ssh-passthrough-${mode}";
      runtimeInputs = [ pkgs.openssh ];
      text = ''
        export RELAY_MODE=${mode}
        export RELAY_KEY=${lib.escapeShellArg cfg.identityFile}
        export RELAY_USER=${lib.escapeShellArg cfg.user}
        export RELAY_HOST=${lib.escapeShellArg cfg.upstream.host}
        export RELAY_PORT=${toString cfg.upstream.port}
        export RELAY_APP=${lib.escapeShellArg cfg.appPath}
        export RELAY_CONFIG=${lib.escapeShellArg cfg.configPath}
      ''
      + builtins.readFile ./scripts/relay.sh;
    };

  keys = relay "keys";
  serv = relay "serv";
in
{
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.services.openssh.enable;
        message = "nebulis.sshPassthrough needs the host's sshd (services.openssh.enable)";
      }
    ];

    users.groups.${cfg.user} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      description = "git over SSH, relayed to the cluster";
      home = "/var/empty";
      # sshd runs the forced commands through the user's shell. No password:
      # `*` is not a locked account, but nothing matches it.
      shell = "${pkgs.bash}/bin/bash";
      hashedPassword = "*";
    };

    age.secrets."ssh-passthrough-key" = {
      file = cfg.secretFile;
      owner = cfg.user;
      group = cfg.user;
      mode = "0400";
    };

    # sshd refuses an AuthorizedKeysCommand whose path crosses a directory
    # others can write to, and /nix/store is group-writable (nixbld): the
    # command is a copy under /etc/ssh, not the store path or a link to it
    # (a `mode` makes NixOS copy instead of link).
    environment.etc."ssh/ssh-passthrough-keys" = {
      source = lib.getExe keys;
      mode = "0555";
    };

    # Only this user is relayed. Everyone else is unchanged: Match blocks end
    # the file's global settings, so they come last (extraConfig is appended).
    services.openssh.extraConfig = ''
      Match User ${cfg.user}
        AuthenticationMethods publickey
        AuthorizedKeysFile none
        AuthorizedKeysCommand /etc/ssh/ssh-passthrough-keys %u %t %k
        AuthorizedKeysCommandUser ${cfg.user}
        AcceptEnv GIT_PROTOCOL
        AllowAgentForwarding no
        AllowTcpForwarding no
        X11Forwarding no
        PermitTTY no
    '';

    systemd.tmpfiles.rules =
      map (dir: "d ${dir} 0755 root root -") (lib.unique (map dirOf cfg.commandPaths))
      ++ map (path: "L+ ${path} - - - - ${lib.getExe serv}") cfg.commandPaths;
  };
}
