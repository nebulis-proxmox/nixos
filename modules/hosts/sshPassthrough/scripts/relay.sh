# Runs a Forgejo command in the container, over SSH, for sshd on this host.
# Set by the wrapper (nixos.nix): RELAY_MODE (keys or serv), RELAY_KEY,
# RELAY_USER, RELAY_HOST, RELAY_PORT, RELAY_APP and RELAY_CONFIG.

# Single-quotes a word for the shell on the other side. The words are chosen
# by whoever connects (SSH_ORIGINAL_COMMAND), so they must never be parsed.
q() {
  local s=${1//\'/\'\\\'\'}
  printf "'%s'" "$s"
}

case $RELAY_MODE in
  keys)
    # sshd's AuthorizedKeysCommand, called with the user, the key type and
    # the key (%u %t %k): prints the authorized_keys lines Forgejo has for it.
    cmd="$(q "$RELAY_APP") keys -c $(q "$RELAY_CONFIG") -e $(q "$RELAY_USER") -u $(q "$1") -t $(q "$2") -k $(q "$3")"
    ;;
  serv)
    # The command of an authorized_keys line (`serv key-N`), run for a client
    # that asked for `git-upload-pack ...` and the like.
    cmd="SSH_ORIGINAL_COMMAND=$(q "${SSH_ORIGINAL_COMMAND:-}") $(q "$RELAY_APP")"
    for arg in "$@"; do
      cmd="$cmd $(q "$arg")"
    done
    ;;
  *)
    echo "unknown RELAY_MODE: $RELAY_MODE" >&2
    exit 2
    ;;
esac

# The container's host key is not pinned: the traffic stays on this host, to a
# cluster IP, and the relay key only opens the container's own SSH server.
exec ssh -T -F /dev/null \
  -i "$RELAY_KEY" -o IdentitiesOnly=yes -o BatchMode=yes \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  -o ConnectTimeout=5 -o SendEnv=GIT_PROTOCOL \
  -p "$RELAY_PORT" "$RELAY_USER@$RELAY_HOST" "$cmd"
