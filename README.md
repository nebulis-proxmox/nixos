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
./scripts/install_fleet.sh lh-nbg1=78.18.1.212 lh-hel1=2.29.187.87 \
    lh-fsn1=91.99.148.24 qemu-home=root@127.0.0.1:2222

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
  seed = "lh-nbg1";
  endpoint = "https://lhs.nebulis.dev";
  tunnel.id = "<UUID>";
};
```

and deploy the lighthouses first (they bring the tunnel up), then the other
hosts. Nodes forget a lighthouse CA saved at an earlier enrolment, so they
trust Cloudflare's certificate.

## Manipulating users

```bash
# Add a new user
./scripts/add_user.sh
```

## Upgrade on host

```bash
nixos-rebuild switch --refresh --flake github:nebulis-proxmox/nixos --upgrade
````
