# Forgejo runner in a throwaway microVM (proof of concept)

One NixOS microVM (cloud-hypervisor, via [microvm.nix](https://github.com/astro/microvm.nix))
per CI job. The VM boots, registers nothing itself (the host pre-registered an
**ephemeral** runner with a shared secret), runs one job with
`forgejo-runner one-job`, and powers off. Nothing is shared with the node but
a per-run directory holding the secret, mounted with virtiofs.

```text
run.sh (root, on the node)
  forgejo forgejo-cli actions register --ephemeral --secret S   (org scope)
  tap fjvm0 + nft table inet fjvm   10.200.0.0/24, NAT to the internet only
  virtiofsd-run, microvm-run        boots result/ (vm.nix)
    fj-runner.service               create-runner-file; one-job --wait; poweroff
```

Labels: `vm-host` (the job runs in the VM itself) and `vm-docker`
(`docker://alpine:3.22`, dockerd inside the VM).

## Try it

```bash
nix build ./utils/forgejo-microvm     # on the node (x86_64-linux)
./run.sh                              # as root, on the node; then queue a job
```

The node's configuration is not touched: `run.sh` creates a tap and an nft
table, both removed with `ip link del fjvm0; nft delete table inet fjvm`.

## What was measured (bm01, AMD 5950X)

| | |
|---|---|
| Kernel + init to the runner starting | about 8 s (includes starting virtiofsd and cloud-hypervisor) |
| Whole VM lifetime for a hello-world job | 16 s (host label), 16 s (docker label, `alpine` pulled from Docker Hub) |
| Inside the VM | own kernel (6.18), 4 vCPUs, 4 GiB, `/dev/kvm` available (nested virtualization works) |
| Reachable from the VM | internet, and Forgejo's pod on :3000 |
| Not reachable from the VM | the node (116.202.53.235), the cluster (10.112/16, 10.244/16), other private ranges |

## Not done yet

- A NixOS module (`nebulis.forgejoRunners`): a templated systemd unit, a pool of N VMs
  restarted clean after each job, the tap/nft setup as NixOS configuration.
- Persistent caches (a registry mirror, a Nix store cache) so image pulls are not repeated.
- Resource limits per VM beyond vCPU and memory, and a job timeout.
- Registration flow that does not exec into the Forgejo pod (an API token scoped to
  runner registration, or `POST /api/v1/orgs/{org}/actions/runners`).
- `create-runner-file` is deprecated in runner v13: declare the connection in the
  runner's configuration instead.
- Secrets reach jobs through Forgejo as usual; a job can read its own VM's `/job`
  (the runner secret of an ephemeral runner, useless after its one job).
