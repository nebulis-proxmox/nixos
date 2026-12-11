#!/usr/bin/env bash
# Rolling switch of running hosts: one at a time, in the order given (workers
# first, the control plane last), and after each one every Kubernetes node
# that was Ready must be Ready again before the next. Builds on the target, like the
# installer, downloading what it can from the binary cache rather than from
# this machine. Stops at the first host that doesn't come back.
#
# When the switch brings a new Kubernetes version, the lighthouses (control
# planes) go first whatever the order given, and each host's automatic
# upgrade (kubeadm-upgrade.service) must finish before the next.
#
#   scripts/deploy_fleet.sh --via <lighthouse> <host>=<[user@]address[:port]> ...
#   scripts/deploy_fleet.sh --via <ip> bm01-fsn1=<ip>
#
# --via is a lighthouse to ask for the node list (kubectl runs there).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

[ "${1:-}" = --via ] && [ $# -ge 3 ] || { sed -n '2,13p' "$0"; exit 1; }
via=$2
shift 2
total=$#

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
nodes() {
    ssh "${ssh_opts[@]}" "root@$via" \
        'kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes --no-headers' 2>/dev/null
}
# Nodes already down don't block a deploy: moving a Minecraft server off a
# dead node is one.
down=$(nodes | awk '$2 != "Ready" {printf "%s ", $1}')
[ -z "$down" ] || echo "already not Ready, and left out of the health check: $down"
ready() { # every other node Ready, and enough of them
    nodes | awk -v n="$total" -v down="$down" '
        BEGIN { k = split(down, a, " "); for (i = 1; i <= k; i++) was[a[i]] = 1 }
        $2 == "Ready" {r++}
        $2 != "Ready" && !($1 in was) {bad++}
        END {exit !(r > 0 && r >= n - k && !bad)}'
}

for arg in "$@"; do
    [[ $arg == *=* ]] || { echo "not <host>=<target>: $arg" >&2; exit 1; }
done

# A Kubernetes version change: control planes first (workers wait for them,
# and a kubelet must not be newer than the API server for longer than that).
config() { nix eval --raw ".#nixosConfigurations.\"$1\".$2" 2>/dev/null; }
running=$(ssh "${ssh_opts[@]}" "root@$via" \
    'kubectl --kubeconfig /etc/kubernetes/admin.conf get --raw /version' | jq -r .gitVersion)
wanted=v$(config "${1%%=*}" pkgs.unstable.kubernetes.version)
if [ "$running" != "$wanted" ]; then
    echo "Kubernetes $running -> $wanted: control planes first"
    first=() rest=()
    for arg in "$@"; do
        if [ "$(config "${arg%%=*}" "config.inventory.hosts.\"${arg%%=*}\".orbitae.role")" = lighthouse ]; then
            first+=("$arg")
        else
            rest+=("$arg")
        fi
    done
    set -- ${first[@]+"${first[@]}"} ${rest[@]+"${rest[@]}"}
fi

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
        --target-host "$target" --build-host "$target" --no-reexec --use-substitutes 2>&1 | tail -n 3
    # The upgrade runs on after the switch: wait for it to finish (no such
    # unit, "dead": not a Kubernetes node, or autoUpgrade is off).
    state=
    for _ in $(seq 120); do
        state=$(ssh "${ssh_opts[@]}" -p "$port" "$target" \
            systemctl show -p SubState --value kubeadm-upgrade.service 2>/dev/null || true)
        case $state in exited | dead | failed) break ;; esac
        sleep 10
    done
    case $state in
    exited | dead) ;;
    *) echo "$host: kubeadm-upgrade is '$state' (journalctl -u kubeadm-upgrade); stopping" >&2; exit 1 ;;
    esac
    for _ in $(seq 60); do
        ready && break
        sleep 5
    done
    ready || { echo "$host: the cluster is not healthy after the switch; stopping" >&2; exit 1; }
    echo "   cluster healthy"
done
