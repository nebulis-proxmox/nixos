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
variables needed: GRUB installs to the removable path). The installer then
runs on one CPU (secondary CPUs don't restart after kexec under HVF); the
installed system gets them all back. A port-forwarded SSH (`host:2222`)
is kept across the kexec (`install_fleet.sh` passes the port on).

## Manipulating users

```bash
# Add a new user
./scripts/add_user.sh
```

## Upgrade on host

```bash
nixos-rebuild switch --refresh --flake github:nebulis-proxmox/nixos --upgrade
````
