#!/usr/bin/env bash
# Replace the admin token that mints join tokens (POST /v1/tokens): a new
# random token in secrets/orbitae-admin-token.age, a rolling switch of the
# lighthouses (a changed ciphertext restarts the lighthouse), then a check
# that the old token is refused and the new one accepted.
#
#   scripts/rotate_admin_token.sh <lighthouse>=<[user@]address> ...
#   scripts/rotate_admin_token.sh lh-nbg1=78.18.1.212
#
# The new .age file is left for you to commit. Nothing is printed of either
# token.
set -euo pipefail

rootdir=$(git rev-parse --show-toplevel)
cd "$rootdir"
[ $# -gt 0 ] || { sed -n '2,12p' "$0"; exit 1; }
endpoint=$(nix eval --raw ".#nixosConfigurations.\"$(ls hosts/nixos | head -n1)\".config.inventory.orbitae.endpoint" 2>/dev/null)

agenix() { (cd secrets && nix run github:ryantm/agenix -- "$@"); }
# Status of POST /v1/tokens with the given token and no roles: 400 means the
# token is accepted (and nothing is minted), 401 refused.
probe() {
    curl -s -o /dev/null -w '%{http_code}' -X POST "$endpoint/v1/tokens" \
        -H 'content-type: application/json' -d '{"roles":[]}' -H @- <<<"authorization: Bearer $1"
}

old=$(agenix -d orbitae-admin-token.age)
[ "$(probe "$old")" = 400 ] || echo "note: the current token isn't accepted at $endpoint (continuing)" >&2

new=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')
backup=$(mktemp)
cp secrets/orbitae-admin-token.age "$backup"
trap 'rm -f "$backup"; unset old new' EXIT
# agenix reads the new content from stdin when it isn't a terminal.
printf '%s' "$new" | agenix -e orbitae-admin-token.age
# A wrong or empty token would keep every lighthouse from starting: only go on
# if the file decrypts to exactly the new token.
if [ "$(agenix -d orbitae-admin-token.age)" != "$new" ]; then
    cp "$backup" secrets/orbitae-admin-token.age
    echo "the new token didn't encrypt properly; the old file is back, nothing was deployed" >&2
    exit 1
fi
echo "new token encrypted for the lighthouses and the admins"

for arg in "$@"; do
    host=${arg%%=*} target=${arg#*=}
    [[ $target == *@* ]] || target="root@$target"
    echo "switching $host"
    nix run nixpkgs#nixos-rebuild -- switch --flake ".#$host" \
        --target-host "$target" --build-host "$target" --no-reexec >/dev/null
done

for _ in $(seq 30); do
    [ "$(probe "$new")" = 400 ] && break
    sleep 5
done
[ "$(probe "$new")" = 400 ] || { echo "the new token is not accepted at $endpoint" >&2; exit 1; }
[ "$(probe "$old")" = 401 ] || { echo "the old token is still accepted at $endpoint" >&2; exit 1; }
echo "rotated: the new token works, the old one is refused. Commit secrets/orbitae-admin-token.age."
