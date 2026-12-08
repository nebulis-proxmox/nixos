#!/usr/bin/env bash
# Wipe a machine and install one inventory host on it with nixos-anywhere.
#
#   scripts/install_host.sh <host> <[user@]address> [nixos-anywhere args...]
#   scripts/install_host.sh qemu-home debian@127.0.0.1 --ssh-port 2222
#
# The machine gets two files besides the system:
#   /etc/ssh/<host>                        its agenix identity (from secrets/<host>.age)
#   /var/lib/orbitae-secrets/join-token    a one-time mesh join token, minted
#                                          through the lighthouse endpoint with
#                                          the admin token
# except for the seed when it is the inventory's only lighthouse, or when no
# fleet answers behind the endpoint: it gets
#   /var/lib/orbitae-secrets/bootstrap     start a new fleet (etcd, kubeadm
#                                          init); it mints its own token
# Otherwise a seed reinstalled into a running fleet joins it like any
# lighthouse.
# The user, if not root, needs passwordless sudo.
set -euo pipefail

hostname=${1:-}
target=${2:-}
shift $(($# < 2 ? $# : 2))

rootdir=$(git rev-parse --show-toplevel)
cd "$rootdir"

if [ -z "$hostname" ]; then
    hostname=$(nix run "$rootdir/utils/gum" -- choose --header "Installing host:" $(ls "$rootdir/hosts/nixos"))
fi
echo -e "$(tput setaf 99)Installing host: $(tput setaf 212)$hostname$(tput sgr0)"

if [ -z "$target" ]; then
    target=$(nix run "$rootdir/utils/gum" -- input --placeholder "root@127.0.0.1" --header "Target to install:" --header.foreground="99" --prompt.foreground="212")
fi
[[ $target == *@* ]] || target="root@$target"
echo -e "$(tput setaf 99)Target: $(tput setaf 212)$target$(tput sgr0)"

# --ssh-port, if given, for known_hosts cleanup.
port=22
prev=
for a in "$@"; do
    [ "$prev" = --ssh-port ] && port=$a
    prev=$a
done

config() {
    nix eval --raw ".#nixosConfigurations.\"$hostname\".config.$1" 2>/dev/null
}
seed=$(config inventory.orbitae.seed)
endpoint=$(config inventory.orbitae.endpoint)
role=$(config "inventory.hosts.\"$hostname\".orbitae.role")
# Behind a tunnel: Cloudflare's public certificate. Else the lighthouse's own.
curl_ca=()
if [ "$(nix eval ".#nixosConfigurations.\"$hostname\".config.inventory.orbitae.tunnel" --apply 't: t == null' 2>/dev/null)" = true ]; then
    curl_ca=(--cacert "$rootdir/certs/ca-orbitae-tls.crt")
fi

temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT

install -d -m 755 "$temp/etc/ssh"
(cd secrets && nix run github:ryantm/agenix -- -d "$hostname.age") >"$temp/etc/ssh/$hostname"
chmod 600 "$temp/etc/ssh/$hostname"

# Is there a fleet behind the endpoint? 0: yes, 1: no (nothing listens, or no
# tunnel connector: Cloudflare's 530), 2: can't tell (a connector whose
# lighthouse doesn't answer).
fleet() {
    local code
    code=$(curl -s ${curl_ca[@]+"${curl_ca[@]}"} -o /dev/null -w '%{http_code}' --max-time 15 \
        "$endpoint/readyz" || true)
    case $code in
    000 | 530) return 1 ;;
    502 | 504) return 2 ;;
    *) return 0 ;;
    esac
}

bootstrap=false
others=$(nix eval ".#nixosConfigurations.\"$hostname\".config.inventory.hosts" --apply \
    "h: builtins.length (builtins.filter (n: n != \"$seed\" && h.\${n}.orbitae.role == \"lighthouse\") (builtins.attrNames h))" 2>/dev/null)
if [ "$hostname" = "$seed" ] && [ "$others" = 0 ]; then
    # Nobody to join: whatever answers the endpoint now is this very machine,
    # about to be wiped. (Its data comes back with `nebulis-restore`.)
    bootstrap=true
elif [ "$hostname" = "$seed" ]; then
    # Only a fleet that stays absent for half a minute counts as none:
    # bootstrapping next to a live one would start a second fleet.
    absent=0
    for attempt in $(seq 30); do
        status=0
        fleet || status=$?
        case $status in
        0) absent=0; break ;;
        1) absent=$((absent + 1)) ;;
        2) absent=0 ;;
        esac
        [ "$absent" -ge 4 ] && { bootstrap=true; break; }
        [ "$attempt" = 30 ] && { echo "can't tell whether a fleet runs behind $endpoint" >&2; exit 1; }
        sleep 10
    done
fi

if $bootstrap; then
    echo "$hostname bootstraps a new fleet"
    install -d -m 700 "$temp/var/lib/orbitae-secrets"
    touch "$temp/var/lib/orbitae-secrets/bootstrap"
else
    # The endpoint answers once the seed is installed and up: retry until then.
    echo "minting a $role join token through $endpoint"
    install -d -m 700 "$temp/var/lib/orbitae-secrets"
    admin=$(cd secrets && nix run github:ryantm/agenix -- -d orbitae-admin-token.age)
    for attempt in $(seq 60); do
        if curl -fsS ${curl_ca[@]+"${curl_ca[@]}"} --max-time 20 \
            -H @- -H 'content-type: application/json' \
            -d "{\"roles\":[\"$role\"]}" "$endpoint/v1/tokens" <<<"authorization: Bearer $admin" |
            jq -re .token >"$temp/var/lib/orbitae-secrets/join-token"; then
            break
        fi
        [ "$attempt" = 60 ] && { echo "could not mint a token through $endpoint" >&2; exit 1; }
        sleep 10
    done
    unset admin
    chmod 600 "$temp/var/lib/orbitae-secrets/join-token"
fi

# An attempt cut off midway leaves the machine in the installer, where its
# `nix-daemon` can outlive the lost connection and keep the new disk mounted:
# partitioning then fails on every retry. Clear that first (the installer's
# host key is a throwaway one).
clear_leftovers() {
    ssh -p "$port" -o BatchMode=yes -o ConnectTimeout=10 -o ControlPath=none \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    "root@${target#*@}" 'bash -s' <<'CLEANUP'
[ "$(cat /proc/sys/kernel/hostname)" = nixos-installer ] || exit 0
for p in /proc/[0-9]*; do
    if tr '\0' ' ' <"$p/cmdline" 2>/dev/null | grep -q -- '--store local?root=/mnt'; then
        echo "killing a leftover of an earlier attempt: ${p#/proc/}"
        kill -9 "${p#/proc/}" || true
    fi
done
if grep -q ' /mnt[ /]' /proc/mounts; then
    sleep 2
    umount -R /mnt && echo "unmounted /mnt"
fi
CLEANUP
}
# Wait out a network that is still down: skipping this would waste the attempt.
# (Any other failure, such as no root login yet, is nixos-anywhere's business.)
for _ in $(seq 30); do
    out=$(clear_leftovers 2>&1) && status=0 || status=$?
    [ -z "$out" ] || echo "$out"
    [ "$status" != 0 ] && grep -q 'ssh: connect to host' <<<"$out" || break
    echo "waiting to reach $target"
    sleep 10
done

nix run github:nix-community/nixos-anywhere -- \
    --build-on remote \
    --extra-files "$temp" \
    --generate-hardware-config nixos-generate-config "$rootdir/hosts/nixos/$hostname/hardware-configuration.nix" \
    --flake ".#$hostname" \
    --target-host "$target" "$@"

# The machine has new host keys.
address=${target#*@}
if [ "$port" = 22 ]; then
    ssh-keygen -R "$address" >/dev/null 2>&1 || true
else
    ssh-keygen -R "[$address]:$port" >/dev/null 2>&1 || true
fi
echo "$hostname installed"
