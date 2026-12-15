# NixOS configuration for nebulis instances

> [!NOTE]  
> First runs of commands on this page can be long due to nix building its internal store

## Prerequisites

* `nix`

```bash
# Will install nix
curl -fsSL https://install.determinate.systems/nix | sh -s -- install --determinate
```

## Manipulating secrets

```bash
# Add a new SSH based identity
./scripts/add_identity.sh

# Add, edit, rekey for other identities or remove secrets
# ./scripts/edit_secrets.sh
```

## Manipulating hosts

```bash
# Install a specific host: <host> <[user@]address> [nixos-anywhere args]
./scripts/install_host.sh

# Wipe and install the whole inventory: the seed lighthouse first, then the rest
./scripts/install_fleet.sh bm01-fsn1=<ip>

# Add or remove hosts
# ./scripts/edit_hosts.sh
```

A target may run any Linux reachable over SSH as root, or as a user with
passwordless sudo: nixos-anywhere kexecs into an installer first.

QEMU VMs on Apple Silicon (HVF) must boot with a device tree, not ACPI:
after kexec, an ACPI-booted kernel comes up without firmware tables and QEMU
exits. Run them as `-M virt,acpi=off` with the EDK2 firmware (no EFI
variables needed: GRUB installs to the removable path). Install with
`-smp 1`: secondary CPUs don't restart after kexec under HVF, and the
installer kernel then often hangs or panics (soft lockups, a NULL dereference
in cgroup stats). Restart the VM with all its CPUs once it is installed. A port-forwarded SSH (`host:2222`)
is kept across the kexec (`install_fleet.sh` passes the port on).

Non-seed hosts get a one-time join token minted through the lighthouse
endpoint (`inventory.orbitae.endpoint`, `POST /v1/tokens`) with the admin
token in `secrets/orbitae-admin-token.age`.

## The fleet

For now one server, `bm01-fsn1`, which is lighthouse, Kubernetes control plane
and worker at once. It is a Hetzner dedicated server (Ryzen 9 5950X, 128 GB,
six NVMe disks):

| Array | Disks | btrfs | Usable | Holds |
| --- | --- | --- | --- | --- |
| `system` | 2 x 3.84 TB | RAID 1 | 3.84 TB | boot partitions, `/`, `/nix`, `/persist`, logs, `/persist/bulk` (the free room, for large files) |
| `data` | 4 x 1.92 TB | RAID 10 | 3.84 TB | `/persist/save` (application data), container images, kubelet storage |

There is no swap. One server means no redundancy beyond its disks: keep backups
elsewhere.

### Install it

**This wipes all six disks.** Before:

1. Back up what is on the server.
2. Stop any other fleet using the same lighthouse endpoint (the previous test
   hosts): two fleets behind one Cloudflare tunnel get each other's requests.

```bash
./scripts/install_host.sh bm01-fsn1 root@<ip>
```

If it doesn't come back, boot Hetzner's rescue system from Robot and run the
same command against it.

### A disk died

The server keeps running on the disks that are left, and still boots (about
30 seconds slower, while it waits for the missing one). Nothing alerts you:
check now and then. Find the dead disk, then replace it in its array (`system`
is mounted at `/`, `data` at `/persist/save`). These steps haven't been
rehearsed:

```bash
btrfs filesystem show          # the array with a missing device
btrfs device stats /           # error counters
# After Hetzner swapped the disk: partition the new one like its neighbours
# (for a system disk: sgdisk -R <new> <healthy>; sgdisk -G <new>), then
btrfs replace start <missing devid> /dev/disk/by-id/<new disk>-part<N> <mountpoint>
btrfs replace status <mountpoint>
# What was written while the disk was missing may have a single copy:
btrfs balance start -dconvert=<raid1|raid10>,soft -mconvert=<raid1|raid10>,soft <mountpoint>
```

Then put the new disk's ID in `hosts/nixos/bm01-fsn1/bm01-fsn1.nix`. A new
system disk also needs its boot partition: `mkfs.vfat` it with the old
partition label (`sgdisk -c 1:disk-system<i>-ESP <new>`), mount it and switch.

## Applications

NixOS stops at the cluster. What runs on it is in
[nebulis-infrastructure/kubernetes](https://fj.nebulis.dev/nebulis-infrastructure/kubernetes)
(on Forgejo, mirrored to github.com/nebulis-proxmox/kubernetes),
applied by Flux, which NixOS installs (`nebulis.flux`) with a read-only deploy
key to that repository (`secrets/flux-deploy-key.age`) and the key it decrypts
secrets with (`secrets/flux-age-key.age`).

Forgejo itself is deployed by Flux from that repository, so Flux can't fetch
it when Forgejo is down: Flux keeps what it has applied, but a cluster rebuilt
from scratch must start from the GitHub mirror. Set `nebulis.flux.url` to
`ssh://git@github.com/nebulis-proxmox/kubernetes` (its host keys are in
`modules/hosts/flux/known_hosts`) and use the GitHub deploy key, which is in the
history of `secrets/flux-deploy-key.age` (`git show c53f657:secrets/flux-deploy-key.age`);
switch back once Forgejo is up.

### Git over SSH on port 22 (`nebulis.sshPassthrough`)

Forgejo runs in the cluster, but its clients connect to the nodes' port 22 (the
Cloudflare proxy does not carry SSH). With `nebulis.sshPassthrough.enable`, this
host's sshd keeps serving everyone as before, and treats the `git` user
specially: it asks the OpenSSH server inside the Forgejo container for the
user's keys (`forgejo keys`, sshd's `AuthorizedKeysCommand`), then runs the
`forgejo serv` command attached to the key there, over SSH. Forgejo's built-in
SSH server can't be the target: it needs the client's own key, which sshd
never has.

```nix
nebulis.sshPassthrough = {
  enable = true;
  # cluster IP of the forgejo-ssh Service (apps/forgejo in the kubernetes repo)
  upstream.host = "10.112.0.22";
};
```

- The host logs in to the container with `secrets/ssh-passthrough-key.age`; its
  public half is in the `forgejo-relay` ConfigMap of the kubernetes repository.
  To rotate: make a new key, `age`/agenix-encrypt it for the same recipients as
  in `secrets/agenix-rules.nix`, and change the ConfigMap in the same step.
- Forgejo writes the path of its binary into every key (`/app/gitea/gitea`),
  and sshd runs that path here: the module puts its relay there (and at
  `/usr/local/bin/gitea` and `forgejo`), so it runs in the container instead.
  `commandPaths` lists them.
- If Forgejo is down, the `git` user can't log in; nobody else is affected.
- Check by hand, from the node: `ssh -T git@localhost` (with a registered key)
  prints Forgejo's greeting.

## Lighthouse endpoint (Cloudflare tunnel)

`inventory.orbitae.endpoint` is the only address in the fleet. Behind a
Cloudflare tunnel, every lighthouse runs a connector, Cloudflare fails over
between them, and the lighthouse API port is only open on the mesh. To set
it up once (needs `cloudflared` logged in to the zone):

```bash
cloudflared tunnel login
cloudflared tunnel create orbitae-lighthouses     # prints the tunnel UUID
cloudflared tunnel route dns orbitae-lighthouses lhs.nebulis.dev
# Encrypt the credentials it wrote (~/.cloudflared/<UUID>.json):
cd secrets && EDITOR="cp ~/.cloudflared/<UUID>.json" nix run github:ryantm/agenix -- -e orbitae-tunnel.json.age
```

Then, in `inventory.nix`:

```nix
config.inventory.orbitae = {
  seed = "bm01-fsn1";
  endpoint = "https://lhs.nebulis.dev";
  tunnel.id = "<UUID>";
};
```

and deploy the lighthouses first (they bring the tunnel up), then the other
hosts. Nodes forget a lighthouse CA saved at an earlier enrolment, so they
trust Cloudflare's certificate.

## Operations

Day-2 tasks. The commands are part of the host configuration, so they exist on
the hosts that need them; nothing is copied there by hand.

### Ship a new orbitae

```bash
# in the orbitae repository, with the version in Cargo.toml committed on main:
scripts/release.sh v0.1.1        # checks, tag, build, release, hash pin

# here:
./scripts/bump_orbitae.sh        # takes it into flake.lock, checks every host evaluates
git commit flake.lock
./scripts/deploy_fleet.sh --via <ip> bm01-fsn1=<ip>
```

`deploy_fleet.sh` switches one host at a time, in the order given (workers
first, the control plane last), and waits for every Kubernetes node to be Ready
before the next; it stops at the first host that doesn't come back.

### Remove a node

On a lighthouse that stays:

```bash
ssh root@<lighthouse> orbitae-remove-node <name>          # prints the plan
ssh root@<lighthouse> orbitae-remove-node --yes <name>    # applies it
# the node is already offline and gone from the registry: add --ip <its mesh IP>
```

It drains and deletes the Kubernetes node, removes its Kubernetes and
orbitae-etcd members (control planes), and deletes its mesh allocation, so it
can no longer renew or announce. Then power the machine off and delete its
line from `inventory.nix`. Its certificate lapses on its own (30 days); its
existing tunnels persist until the other nodes' records of it expire, which is
why the machine must go offline.

### Kubernetes certificates

kubeadm certificates last a year (the CAs, nine). Every control plane renews
them by itself: a weekly timer (`kubeadm-certs-renew`) checks and, when one
expires within 60 days, runs `kubeadm certs renew all` and restarts the
control-plane pods. Do it now, or look first:

```bash
ssh root@<control plane> nebulis-k8s-certs-renew --force
ssh root@<control plane> kubeadm certs check-expiration
```

With a single control plane the API is down for a minute while its pods
restart; workloads keep running. The mesh CA expires in December 2031 (the
lighthouse TLS and etcd CAs in 2036): rotating a CA isn't supported yet
(orbitae trusts one mesh CA), so plan a fleet reinstall or a CA change before
then.

### Kubernetes upgrades

A switch upgrades the cluster. Bump the nixpkgs that Kubernetes and cri-o come
from and roll it out; nothing else to run:

```bash
nix flake update nixpkgs-unstable
./scripts/deploy_fleet.sh --via <lighthouse ip> <host>=<address> ...
```

`kubeadm-upgrade.service` runs on every node after a switch that changes the
version: the first control plane does `kubeadm upgrade apply`, other control
planes `kubeadm upgrade node`, workers wait for the API server to reach their
version first. `deploy_fleet.sh` switches the control planes first for such a
change and waits for each upgrade. One minor version at a time, never
backwards (the unit then fails and changes nothing). Read the Kubernetes
release notes before bumping, and have a backup.

```bash
journalctl -u kubeadm-upgrade        # on a node: what it did
nebulis-k8s-upgrade                  # what it would do (--yes: do it now)
```

Turn it off with `nebulis.kubernetes.autoUpgrade = false`.

### Monitoring

Every host serves Prometheus metrics (`nebulis.monitoring`): node_exporter on 9100, the orbitae agent on 9587, the lighthouse on 9586. No public port is opened; scrape the mesh IPs from a host or a pod. What to alert on is in the orbitae README ("Monitoring and restarts"). No Prometheus server or alert rules are deployed here.

```sh
# on any node
curl -s http://10.100.0.1:9586/metrics | grep ^orbitae_
```

### Backups and restore

Off by default. Set `inventory.backup.repository` in `inventory.nix` (any restic repository, off these hosts) and deploy: every lighthouse then saves, hourly, a snapshot of Kubernetes' etcd, one of orbitae-etcd and its mesh identity. The repository password is `secrets/restic-password.age`; credentials, if the repository needs them, go in `secrets/restic-env.age` as `NAME=value` lines (`environment = true`). Keep a copy of the password: without it, or an admin SSH key to decrypt it, the backups are unreadable.

```sh
# on a lighthouse
systemctl start restic-backups-nebulis   # back up now
restic-nebulis snapshots
nebulis-restore                          # fetch the latest and check it, change nothing
```

Last success is `nebulis_backup_last_success_timestamp_seconds` (node_exporter).

After losing the control plane, reinstall the seed (`./scripts/install_host.sh <seed> root@<ip>`), then on it:

```sh
nebulis-restore --yes                    # replaces both etcds and the identity, reboots
```

Workers need nothing. With several lighthouses the restore starts one-member clusters: the others rejoin orbitae-etcd by themselves; reinstall them to rejoin Kubernetes' etcd.

### Rotate the admin token

The token that mints join tokens (`POST /v1/tokens`, used by the installer)
lives in `secrets/orbitae-admin-token.age`. Rotate it after anyone who could
read it leaves, or on a schedule:

```bash
./scripts/rotate_admin_token.sh bm01-fsn1=<ip>   # every lighthouse
git add secrets/orbitae-admin-token.age && git commit
```

It encrypts a new random token, switches each lighthouse (the changed file
restarts it) and checks that the new token works and the old one is refused.

### Who can decrypt what

`secrets/agenix-rules.nix` lists the lighthouses: they (and the admins) can
decrypt the mesh, TLS and etcd CA keys, the admin token and the tunnel
credentials. Keep that list equal to the lighthouses in `inventory.nix`, and
run `cd secrets && nix run github:ryantm/agenix -- -r` after changing it.
Note that every Kubernetes node, workers included, can decrypt
`ca-kubernetes.key`: the upstream join flow mints a short-lived admin
kubeconfig from it. A compromised worker can therefore forge Kubernetes
credentials; changing that needs a different join mechanism.

## Manipulating users

```bash
# Add a new user
./scripts/add_user.sh
```

## Upgrade on host

```bash
nixos-rebuild switch --refresh --flake git+https://fj.nebulis.dev/nebulis-infrastructure/nixos --upgrade
````
