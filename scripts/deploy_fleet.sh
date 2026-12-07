#!/usr/bin/env bash
# Rolling switch of running hosts: one at a time, in the order given (workers
# first, the control plane last), and after each one every Kubernetes node
# must be Ready again before the next. Builds on the target, like the
# installer. Stops at the first host that doesn't come back.
#
#   scripts/deploy_fleet.sh --via <lighthouse> <host>=<[user@]address[:port]> ...
#   scripts/deploy_fleet.sh --via 78.18.1.212 lh-hel1=2.29.187.87 lh-fsn1=91.99.148.24 \
#       qemu-home=127.0.0.1:2222 lh-nbg1=78.18.1.212
#
# --via is a lighthouse to ask for the node list (kubectl runs there).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

[ "${1:-}" = --via ] && [ $# -ge 3 ] || { sed -n '2,13p' "$0"; exit 1; }
via=$2
shift 2
total=$#

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
ready() { # every node Ready, and at least $total of them
    ssh "${ssh_opts[@]}" "root@$via" \
        'kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes --no-headers' 2>/dev/null |
        awk -v n="$total" '$2 == "Ready" {r++} $2 != "Ready" {bad++} END {exit !(r >= n && !bad)}'
}

for arg in "$@"; do
    [[ $arg == *=* ]] || { echo "not <host>=<target>: $arg" >&2; exit 1; }
    host=${arg%%=*} target=${arg#*=} port=22
    if [[ $target =~ ^(.*):([0-9]+)$ ]]; then
        target=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]}
    fi
    [[ $target == *@* ]] || target="root@$target"
    echo "== $host"
    # The VM's host key changes with every install, and it is on localhost.
    NIX_SSHOPTS="-p $port -o StrictHostKeyChecking=accept-new" \
        nix run nixpkgs#nixos-rebuild -- switch --flake ".#$host" \
        --target-host "$target" --build-host "$target" --no-reexec 2>&1 | tail -n 3
    for _ in $(seq 60); do
        ready && break
        sleep 5
    done
    ready || { echo "$host: the cluster is not healthy after the switch; stopping" >&2; exit 1; }
    echo "   $total nodes Ready"
done
