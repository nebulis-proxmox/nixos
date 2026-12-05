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
#                                          the admin token (not for the seed:
#                                          it mints its own)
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

if [ "$hostname" != "$seed" ]; then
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
