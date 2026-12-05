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
  # The only address in the fleet: the first lighthouse. Everything else
  # (mesh IPs, the other lighthouses, etcd members, Kubernetes API backends)
  # is discovered through the orbitae mesh. In production this becomes a
  # load-balanced endpoint in front of every lighthouse.
  config.inventory.orbitae = {
    seed = "lh-nbg1";
    seedAddress = "78.18.1.212";
  };

  config.inventory.hosts = {
    lh-nbg1 = host "lighthouse";
    lh-hel1 = host "lighthouse";
    lh-fsn1 = host "lighthouse";
    qemu-home = host "worker";
  };
}
