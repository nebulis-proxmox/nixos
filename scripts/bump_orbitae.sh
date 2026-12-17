#!/usr/bin/env bash
# Take the latest orbitae (main on Forgejo, the release binary it pins) into
# flake.lock, and check that every host still evaluates. Commit flake.lock,
# then roll it out with scripts/deploy_fleet.sh.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

before=$(nix flake metadata --json | jq -r .locks.nodes.orbitae.locked.rev)
nix flake update orbitae
after=$(nix flake metadata --json | jq -r .locks.nodes.orbitae.locked.rev)
if [ "$before" = "$after" ]; then
    echo "orbitae is already at ${after:0:10}"
    exit 0
fi
echo "orbitae ${before:0:10} -> ${after:0:10}"

for dir in hosts/nixos/*/; do
    host=$(basename "$dir")
    printf '%s: ' "$host"
    nix eval --raw ".#nixosConfigurations.\"$host\".config.system.build.toplevel.drvPath" >/dev/null
    echo "evaluates"
done
echo "now: git commit flake.lock, then scripts/deploy_fleet.sh"
