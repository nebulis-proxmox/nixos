# Shared by restore.sh and backup.sh. A server's world belongs to the node
# that made its latest backup.
set -euo pipefail
world=/worlds/$SERVER

# "<node> <snapshot id>" of the latest backup, nothing if there is none.
latest() {
    local json
    json=$(restic snapshots --tag "$SERVER" --json --retry-lock 5m) || return 1
    jq -r 'sort_by(.time) | last // empty | "\(.hostname) \(.short_id)"' <<<"$json"
}

snapshot() {
    local args=() dir
    for dir in $EXCLUDE; do
        args+=(--exclude "$world/$dir")
    done
    restic backup --quiet --retry-lock 5m --host "$NODE" --tag "$SERVER" "${args[@]}" "$world"
}
