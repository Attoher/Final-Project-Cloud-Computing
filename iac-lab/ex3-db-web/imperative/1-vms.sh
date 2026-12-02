#!/usr/bin/env bash
# 1-vms.sh - step 1, the imperative way: the SSH key, two VMs and a campus port, one call after another.
# A second run fails: the VMs exist already, and nothing here checks that first.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

say "my SSH key into the tenant"
[ -r "$SSH_PUBKEY" ] || { echo "no $SSH_PUBKEY: make one with ssh-keygen -t ed25519" >&2; exit 1; }
# the one check in these scripts: example 2 may have put the same key in already (409)
fp=$(ssh-keygen -lf "$SSH_PUBKEY" | cut -d' ' -f2)
if api GET /tenant/keys | jq -e --arg fp "$fp" 'any(.[]; .fingerprint == $fp)' >/dev/null; then
    echo "$fp: already there"
else
    api POST /tenant/keys "$(jq -n --arg k "$(cat "$SSH_PUBKEY")" '{key: $k}')" | jq -r .fingerprint
fi

say "create $DB_VM"
job POST /tenant/vms "{\"name\": \"$DB_VM\", \"flavor\": \"$FLAVOR\", \"image\": \"$IMAGE\"}"

say "create $WEB_VM"
job POST /tenant/vms "{\"name\": \"$WEB_VM\", \"flavor\": \"$FLAVOR\", \"image\": \"$IMAGE\"}"

say "campus port -> $WEB_VM:80"
api POST /tenant/ports "{\"target\": \"$WEB_VM\", \"port\": 80}" | jq -r '"website: http://\(.connect)/"'

say "wait for SSH"
wait_ssh "$DB_VM"
wait_ssh "$WEB_VM"
echo "$DB_VM $(guest "$DB_VM" ip), $WEB_VM $(guest "$WEB_VM" ip): ready"
