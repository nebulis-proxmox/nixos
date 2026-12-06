#!/usr/bin/env bash
# Wipe and install every inventory host: the seed lighthouse first, then the
# others in parallel (they enrol through the seed).
#
#   scripts/install_fleet.sh <host>=<[user@]address[:port]> ...
#   scripts/install_fleet.sh lh-nbg1=78.18.1.212 lh-hel1=2.29.187.87 \
#       lh-fsn1=91.99.148.24 qemu-home=debian@127.0.0.1:2222
#
# The seed's address must be given (its install comes first). Logs go to
# ./install-logs/<host>.log.
set -euo pipefail

rootdir=$(git rev-parse --show-toplevel)
cd "$rootdir"
[ $# -gt 0 ] || { sed -n '2,10p' "$0"; exit 1; }

seed=$(nix eval --raw ".#nixosConfigurations.\"$(ls hosts/nixos | head -n1)\".config.inventory.orbitae.seed" 2>/dev/null)

mkdir -p install-logs
install_one() { # host=target (bash 3.2: no associative arrays on macOS)
    local host=${1%%=*} target=${1#*=}
    if [[ $target =~ ^(.*):([0-9]+)$ ]]; then
        # The kexec installer keeps the port forwarding (a VM's hostfwd).
        scripts/install_host.sh "$host" "${BASH_REMATCH[1]}" \
            --ssh-port "${BASH_REMATCH[2]}" --post-kexec-ssh-port "${BASH_REMATCH[2]}"
    else
        scripts/install_host.sh "$host" "$target"
    fi >"install-logs/$host.log" 2>&1
}

for arg in "$@"; do
    [[ $arg == *=* ]] || { echo "not <host>=<target>: $arg" >&2; exit 1; }
done

# A running fleet must not meet the new seed: the endpoint (a tunnel all
# lighthouses serve, the old seed included) would lead to old lighthouses,
# the installer would take the fleet for alive and join it instead of
# bootstrapping, and old agents would announce stale records (same mesh CA).
# Stop the mesh on every target first; best effort (a fresh machine has
# nothing to stop; the host keys are about to change anyway).
for arg in "$@"; do
    target=${arg#*=} port=22
    if [[ $target =~ ^(.*):([0-9]+)$ ]]; then
        target=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]}
    fi
    [[ $target == *@* ]] || target="root@$target"
    ssh -p "$port" -o ConnectTimeout=10 -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$target" \
        'units="cloudflared-tunnel-*.service orbitae-agent.service orbitae-lighthouse.service"
         if [ "$(id -u)" = 0 ]; then systemctl stop $units; else sudo systemctl stop $units; fi' \
        </dev/null >/dev/null 2>&1 && echo "stopped the mesh on ${arg%%=*}" || true
done

for arg in "$@"; do
    [ "${arg%%=*}" = "$seed" ] || continue
    echo "installing the seed, $seed (install-logs/$seed.log)"
    install_one "$arg" || { echo "$seed failed: see install-logs/$seed.log" >&2; exit 1; }
    echo "$seed installed"
done

hosts=()
pids=()
for arg in "$@"; do
    host=${arg%%=*}
    [ "$host" = "$seed" ] && continue
    echo "installing $host (install-logs/$host.log)"
    install_one "$arg" &
    hosts+=("$host")
    pids+=($!)
done
failed=0
i=0
while [ $i -lt ${#pids[@]} ]; do
    if wait "${pids[$i]}"; then
        echo "${hosts[$i]} installed"
    else
        echo "${hosts[$i]} failed: see install-logs/${hosts[$i]}.log" >&2
        failed=1
    fi
    i=$((i + 1))
done
exit $failed
