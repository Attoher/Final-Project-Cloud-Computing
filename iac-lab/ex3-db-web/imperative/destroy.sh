#!/usr/bin/env bash
# destroy.sh - delete db1 and www1 (their campus port and addresses go with them).
# The SSH key stays: example 2 uses it too. Fails if a VM is already gone.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

for vm in "$WEB_VM" "$DB_VM"; do
    say "delete $vm"
    job DELETE "/tenant/vms/$vm"
done
rm -f "$EX3/.vdc_known_hosts"
