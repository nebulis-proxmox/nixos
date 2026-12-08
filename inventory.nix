{
  config,
  lib,
  ...
}:
let
  nwmqpaMain = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGDdnrldIg416flniTapS18pv/IRwy6y03D+QmjF9euv";
  host = role: {
    users.enableUsers = [ "nwmqpa" ];
    rootSshKeys = [ nwmqpaMain ];
    orbitae.role = role;
  };
in
{
  # The only address in the fleet: the lighthouse endpoint. Everything else
  # (mesh IPs, the other lighthouses, etcd members, Kubernetes API backends)
  # is discovered through the orbitae mesh.
  #
  # A Cloudflare tunnel that every lighthouse serves (README.md).
  config.inventory.orbitae = {
    seed = "lh-nbg1";
    endpoint = "https://lhs.nebulis.dev";
    tunnel.id = "2967a336-6baa-4d11-8f53-120a4b214e04";
  };

  # Optional restic backups of the control plane, off these hosts (README.md).
  # config.inventory.backup = {
  #   repository = "s3:https://<endpoint>/<bucket>/nebulis";
  #   environment = true; # credentials in secrets/restic-env.age
  # };

  config.inventory.hosts = {
    lh-nbg1 = host "lighthouse";
    lh-hel1 = host "worker";
    lh-fsn1 = host "worker";
    qemu-home = host "worker";
  };
}
