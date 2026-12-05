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
  # Until the Cloudflare tunnel exists, the endpoint is the seed's own
  # address. To move behind the tunnel (see README.md):
  #   endpoint = "https://lhs.nebulis.dev";
  #   tunnel.id = "<tunnel UUID>";
  config.inventory.orbitae = {
    seed = "lh-nbg1";
    endpoint = "https://78.18.1.212:8443";
  };

  config.inventory.hosts = {
    lh-nbg1 = host "lighthouse";
    lh-hel1 = host "lighthouse";
    lh-fsn1 = host "lighthouse";
    qemu-home = host "worker";
  };
}
