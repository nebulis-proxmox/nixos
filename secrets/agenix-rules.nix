let
  # Identities
  nwmqpaMain = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGDdnrldIg416flniTapS18pv/IRwy6y03D+QmjF9euv";

  nwmqpaDerived = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIT3juohQ7S8lU/8T5PEk8peVdDx9IjZCZtWrI30fMij";

  mzlapqMain = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB9XyQ53ztHRg2u8gMTd1JN+WOeJ2WPe91rcc7gbzJNN";

  # Hosts (inventory.nix)
  bm01-fsn1 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE93XUiUTHMgBJxEfsHNtwdSnGRWVAmV9msgBKNBbA7B";

  # Groups
  nwmqpa = [
    nwmqpaMain
    nwmqpaDerived
  ];

  mzlapq = [
    mzlapqMain
  ];

  # orbitae lighthouses; also the Kubernetes control plane. Keep in step with
  # the roles in inventory.nix: whoever is listed here can decrypt the mesh,
  # TLS and etcd CA keys, the admin token and the tunnel credentials, so a
  # worker must not be (rekey with `cd secrets && agenix -r` after a change).
  lighthouses = [
    bm01-fsn1
  ];

  workers = [ ];

  machines = lighthouses ++ workers;

  admins = nwmqpa ++ mzlapq;

  all = machines ++ admins;

  k8s-control-plane = lighthouses;

  # Every Kubernetes node: joining mints a short-lived admin kubeconfig
  # from the cluster CA (see modules/hosts/kubernetes).
  k8s-nodes = machines;
in
{
  # User keys

  # Only this key need only the main key to be deciphered
  "nwmqpaDerivedSshKey.age".publicKeys = [ nwmqpaMain ];

  "nwmqpaPassword.age".publicKeys = machines ++ nwmqpa;

  # Only this key need only the main key to be deciphered
  "mzlapqDerivedSshKey.age".publicKeys = [ mzlapqMain ];

  "mzlapqPassword.age".publicKeys = [ mzlapqMain ];
  # Machine keys: each host's SSH key, its agenix identity
  # (scripts/install_host.sh hands it over at install).
  "bm01-fsn1.age".publicKeys = [ bm01-fsn1 ] ++ admins;

  # CA keys (certificates in certs/)
  "ca-kubernetes.key.age".publicKeys = admins ++ k8s-nodes;
  "ca-kubernetes-front-proxy.key.age".publicKeys = admins ++ k8s-control-plane;
  "ca-etcd.key.age".publicKeys = admins ++ k8s-control-plane;
  "sa-kubernetes.key.age".publicKeys = admins ++ k8s-control-plane;
  # orbitae: mesh CA (node certificates), lighthouse API TLS, lighthouse etcd
  "ca-orbitae-mesh.key.age".publicKeys = admins ++ lighthouses;
  "ca-orbitae-tls.key.age".publicKeys = admins ++ lighthouses;
  "ca-orbitae-etcd.key.age".publicKeys = admins ++ lighthouses;
  # orbitae: admin token for minting join tokens (POST /v1/tokens), and the
  # Cloudflare tunnel credentials behind inventory.orbitae.endpoint
  # (`cloudflared tunnel create`; JSON)
  "orbitae-admin-token.age".publicKeys = admins ++ lighthouses;
  "orbitae-tunnel.json.age".publicKeys = admins ++ lighthouses;
  # Backups (inventory.backup): the restic repository password, and the
  # repository's credentials if it needs some
  "restic-password.age".publicKeys = admins ++ lighthouses;
  "restic-env.age".publicKeys = admins ++ lighthouses;
  # Flux (nebulis.flux): the key it decrypts sops files with (public half in
  # nebulis-proxmox/kubernetes, .sops.yaml), and its read-only deploy key to
  # that repository
  "flux-age-key.age".publicKeys = admins ++ lighthouses;
  "flux-deploy-key.age".publicKeys = admins ++ lighthouses;
  # SSH passthrough (nebulis.sshPassthrough): the key sshd on a host logs in to
  # the git server's container with; its public half is in the manifests
  # (nebulis-proxmox/kubernetes, apps/forgejo)
  "ssh-passthrough-key.age".publicKeys = admins ++ machines;
  # Forgejo runners (nebulis.forgejoRunners): a Forgejo API token of a site
  # administrator (read:admin, write:organization)
  "forgejo-runners-token.age".publicKeys = admins ++ machines;
  # END_SECRETS
}
