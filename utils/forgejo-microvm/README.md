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
| `ubuntu-latest`, `docker` | 4 | 4 GiB | a `catthehacker/ubuntu:act-latest` container, dockerd in the VM |

A profile is an entry in `flake.nix`. `slots` there is the number of VMs that
can run at once; further jobs wait in Forgejo's queue.

`ubuntu-latest` uses `ghcr.io/catthehacker/ubuntu:act-latest`: Ubuntu with
the common tools of GitHub's runners, though far from all of them. The tag
moves; it is picked up when the preloaded disk is rebuilt.

## Preloaded images

A profile's `images` are pulled once by a warm-up VM onto
`/var/lib/fjvm/golden-<profile>.img`; each job VM gets a reflink copy (btrfs:
instant, and nothing a job writes reaches the original). The disk is rebuilt
when the image list changes and every `REFRESH_DAYS` (7). `PRELOAD=0` turns it
off.

## Cache and image mirror

Both run on the node as transient units, on `10.200.255.1` (a dummy interface),
with their data under `/persist/save/apps/fj-runner-cache`.

- **Actions cache** (`fj-cache-<org>`): one `forgejo-runner cache-server` per
  organisation in `ORGS`, each with its own directory, secret and port. A VM
  gets its organisation's secret and the firewall only lets it connect to that
  port, so a job can't read or write another organisation's cache. Within an
  organisation a job runs as root in its VM and can read that secret: treat the
  organisation's cache as shared by all its repositories.
- **Image mirror** (`fj-mirror`): a read-only pull-through cache of Docker Hub,
  shared by all (public images only, no credentials). Used for `services:` and
  Docker Hub job images. It made no measurable difference to job time from this
  node (`postgres:17`: 6-9 s with it, 7-8 s without); what it saves is Docker
  Hub's pull limit.

## Restarts

Each VM runs in its own transient units (`fj-vm<slot>-vm`, `-fs`) with its
state in `/var/lib/fjvm/slot-<slot>/vm.json`. Stopping the controller leaves
them running; the next one picks them up and cleans up after them.

## Try it

```bash
nix build ./utils/forgejo-microvm -o result     # on the node (x86_64-linux)
FORGEJO=http://<forgejo ClusterIP>:3000 VMS=$PWD/result \
  ORGS=nebulis-infrastructure TOKEN_FILE=<file with a write:organization token> ./utils/forgejo-microvm/controller.py
```

`JOB_TIMEOUT` (seconds, default 3600) is enforced by the runner, which reports
the job as cancelled and powers off; the controller kills a VM still up 60 s
later. The node's configuration is not touched.

## What was measured (bm01, AMD 5950X)

| | |
|---|---|
| Dispatch to job started, queue empty | about 10 s (`vm-small`), 17 s (`ubuntu-latest`) |
| VM lifetime | 10 s (`vm-small`, `echo`), 21 s (`ubuntu-latest`, checkout) |
| Warm-up VM | 34 s, 2.4 GiB on disk |
| `ubuntu-latest` job itself, preloaded | 2 s |
| Controller restarted during a job | the job finished, the new controller cleaned up |
| 3 jobs, 2 slots | two ran at once, the third started when a slot freed |
| Reachable from a VM | internet, Forgejo :3000 |
| Not reachable | node (public, tap and WireGuard addresses), cluster API, Forgejo SSH |
| Job already taken or gone | `one-job --handle` exits after 1 s, the VM powers off |

A VM killed from outside (not by the runner's timeout) leaves its job
`running` in Forgejo until Forgejo's own sweep of dead tasks.

## Not done yet

- A NixOS module: controller service, profiles and slots as options, the
  token as a secret, the VMs built with the host.
- A Nix binary cache. Size limits for the cache and mirror. Images are not pinned by digest.
- An overall memory budget (slots are counted, not weighed).
- Repository- or user-level runners: only the organisations in `ORGS` are watched.
- `runs-on` must name exactly one profile.
