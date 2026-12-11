{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nebulis.ssh;
in
{
  config = lib.mkIf cfg.enable {
    services.openssh = {
      settings = {
        PasswordAuthentication = false;
        # Drop sessions whose client vanished: a deploy cut off by a network
        # loss otherwise leaves a `nix-store --serve` holding store locks,
        # and the next deploy waits on it for hours.
        ClientAliveInterval = 30;
        ClientAliveCountMax = 4;
      };
      hostKeys = [
        {
          path = "/etc/ssh/ssh_host_ed25519_key";
          type = "ed25519";
        }
      ];
    };
  };
}
