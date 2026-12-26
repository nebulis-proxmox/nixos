# Forgejo runners (`nebulis.forgejoRunners`)

Each Actions job runs in its own microVM, which powers off afterwards. The
VMs run on the node, outside Kubernetes, and serve every organisation and user
of the Forgejo instance in the cluster. Anyone with an account can therefore run
code on the node's VMs.

## Profiles

| `runs-on` | vCPU / RAM | idle | max | runs as |
| --- | --- | --- | --- | --- |
| `ubuntu-latest`, `docker` | 2 / 4 GiB | 1 | 3 | container `catthehacker/ubuntu:act-latest` |
| `vm-small` | 2 / 2 GiB | 0 | 2 | directly in the VM (no docker) |

Jobs of `ubuntu-latest` get the VM's docker socket (`docker build`,
`docker compose`). That makes a job root in its VM, which is thrown away
afterwards. Ports published by containers are on the VM, not on the job
container's `localhost`. Unlike on GitHub, a bind mount of the workspace
(`-v "$PWD:/w"`) is empty, because the daemon looks for that path on the VM,
not in the job container.

A `runs-on` must name exactly one label. Change or add profiles with
`nebulis.forgejoRunners.profiles` (this replaces the whole set). Jobs beyond
`max` wait in Forgejo's queue. Kubernetes does not know about the VMs' memory:
count up to the sum of `max × memory` (16 GiB by default) as taken.

## Cache and images

- Each organisation and user has its own `actions/cache` server, secret and
  port, and a VM can only reach its owner's. Repositories of one organisation
  share a server: entries are filed per repository, but a hostile job could
  forge another repository of the same organisation.
- New organisations get a cache within 15 s (at once if they queue a job),
  users with their first job. Deleting either deletes its cache.
- Docker Hub pulls go through a mirror on the node. Profile images are
  preloaded and refreshed weekly.
- Neither the caches nor the mirror have a size limit.

## Enabling

`tokenFile` needs an API token of a site administrator with the scopes
`read:admin`, `write:organization` and `write:repository` (a user's
runners are registered in the repository), for instance as an agenix secret:

    nebulis.forgejoRunners = {
      enable = true;
      tokenFile = config.age.secrets.forgejo-runners-token.path;
    };

Logs: `journalctl -u nebulis-forgejo-runners`. The console of the last VM of
each slot is in `/var/lib/forgejo-runners/console-<slot>.log`. Restarting the
service leaves running VMs alone.
