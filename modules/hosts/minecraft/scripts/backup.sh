# Runs beside the server: back the world up every INTERVAL, and once more
# after the server has stopped (a sidecar is stopped after it).
. /scripts/common.sh

rcon() { rcon-cli --host 127.0.0.1 --port 25575 --password "$RCON_PASSWORD" "$@"; }

stopping=0
trap 'stopping=1' TERM
pause() { # interrupted by TERM
    [ "$stopping" = 1 ] && return
    sleep "$1" &
    wait $! || true
}

# Never over a newer copy: if another node has backed this world up since,
# the server has been moved there.
backup() {
    local newest
    [ -e "$world/server.properties" ] || { echo "no world yet"; return 0; }
    newest=$(latest) || { echo "repository unreachable: no backup" >&2; return 1; }
    if [ -n "$newest" ] && [ "${newest%% *}" != "$NODE" ]; then
        echo "this world has moved to ${newest%% *}: not backing up" >&2
        return 1
    fi
    snapshot && echo "$(date -u +%FT%TZ) backed up"
}

# With world saving paused, so files don't change under restic.
live_backup() {
    rcon save-off >/dev/null || { echo "server not answering: no backup" >&2; return 1; }
    local status=0
    rcon save-all flush >/dev/null && backup || status=1
    rcon save-on >/dev/null || true
    return $status
}

until [ "$stopping" = 1 ] || rcon list >/dev/null 2>&1; do
    pause 10
done

runs=0
while [ "$stopping" = 0 ]; do
    if live_backup; then
        # shellcheck disable=SC2086
        if [ $((runs % 96)) = 0 ]; then
            restic unlock --quiet || true
            restic forget --quiet --retry-lock 5m --tag "$SERVER" --group-by tags $KEEP --prune ||
                echo "pruning failed" >&2
        fi
        runs=$((runs + 1))
    fi
    pause "$INTERVAL"
done

echo "server stopped: last backup"
backup || true
