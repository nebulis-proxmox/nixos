# Forgejo runners in on-demand microVMs (proof of concept)

One NixOS microVM (cloud-hypervisor, via [microvm.nix](https://github.com/astro/microvm.nix))
per CI job, booted only when a job is queued. With an empty queue there is no
VM, tap or firewall table; only `controller.py` polling Forgejo.

```text
controller.py (root, on the node), every 3 s
  GET  /api/v1/orgs/{org}/actions/runners/jobs      waiting jobs and their handles
  POST /api/v1/orgs/{org}/actions/runners           ephemeral runner: uuid, token
  tap fjvm<slot> + nft table inet fjvm              internet and Forgejo :3000 only
  boot <profile>-<slot>                             /job: instance, uuid, token, handle, timeout
    fj-runner.service                               forgejo-runner one-job --handle; poweroff
  on power-off: remove tap, runner, slot directory
```

| `runs-on` | vCPU | memory | job runs in |
|---|---|---|---|
| `vm-small` | 2 | 2 GiB | the VM |
| `vm-docker` | 4 | 4 GiB | an `alpine` container, dockerd in the VM (8 GiB scratch disk) |

A profile is an entry in `flake.nix`. `slots` there is the number of VMs that
can run at once; further jobs wait in Forgejo's queue.

## Try it

```bash
nix build ./utils/forgejo-microvm -o result     # on the node (x86_64-linux)
FORGEJO=http://<forgejo ClusterIP>:3000 VMS=$PWD/result \
  TOKEN_FILE=<file with a write:organization token> ./utils/forgejo-microvm/controller.py
```

`JOB_TIMEOUT` (seconds, default 3600) is enforced by the runner, which reports
the job as cancelled and powers off; the controller kills a VM still up 60 s
later. The node's configuration is not touched.

## What was measured (bm01, AMD 5950X)

| | |
|---|---|
| Dispatch to job started, queue empty | about 10 s (poll, boot, registration) |
| VM lifetime for an `echo` job | 10 s (`vm-small`), 13–14 s (`vm-docker`) |
| 3 jobs, 2 slots | two ran at once, the third started when a slot freed |
| Reachable from a VM | internet, Forgejo :3000 |
| Not reachable | node (public, tap and WireGuard addresses), cluster API, Forgejo SSH |
| Job already taken or gone | `one-job --handle` exits after 1 s, the VM powers off |

A VM killed from outside (not by the runner's timeout) leaves its job
`running` in Forgejo until Forgejo's own sweep of dead tasks.

## Not done yet

- A NixOS module: controller service, profiles and slots as options, the
  token as a secret, the VMs built with the host.
- Caches: a registry mirror and a Nix store cache.
- An overall memory budget (slots are counted, not weighed).
- Repository- or user-level runners: only one organisation is watched.
- `runs-on` must name exactly one profile.
