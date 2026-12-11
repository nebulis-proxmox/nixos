# Runs before the server starts: make sure this disk has the latest world.
. /scripts/common.sh

restic cat config >/dev/null 2>&1 || restic init || restic cat config >/dev/null

# Without the repository there is no telling whether the copy here is stale:
# fail, and be retried.
newest=$(latest)
if [ -z "$newest" ]; then
    echo "no backup yet: starting with what is on this disk"
    mkdir -p "$world"
    exit 0
fi
read -r owner id <<<"$newest"
if [ "$owner" = "$NODE" ] && [ -n "$(ls -A "$world" 2>/dev/null)" ]; then
    echo "$NODE made the latest backup: keeping the copy on this disk"
    exit 0
fi

echo "restoring backup $id, made on $owner"
rm -rf "$world.restoring"
restic restore --retry-lock 5m "$id:$world" --target "$world.restoring"
if [ -n "$(ls -A "$world" 2>/dev/null)" ]; then
    # One older copy is kept, in case.
    rm -rf "$world.replaced"
    mv "$world" "$world.replaced"
fi
rm -rf "$world"
mv "$world.restoring" "$world"
# Claim the world before starting: a node thought dead must see it has moved.
snapshot
echo "restored"
