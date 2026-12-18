#!/usr/bin/env bash
# Capacity 02: the --max-hosts limit (2): with both hosts full, a third one is refused.
# Leaves container big running, for 03.
#   sudo provider/tests/capacity/02-limit-max-hosts.sh
set -u
GROUP=capacity
. "$(dirname "$0")/../common.sh"
need_cluster
need_web
need_big
if has extra; then del extra; fi

{ echo "### both hosts are in use"; $SD
  h "container extra (600 MB): no host has room and the tenant already has --max-hosts (2) hosts"
  add extra 600
  h "its record (the error)"; vdc GET /addon/containers/extra; echo
  h "remove the record"; del extra
} 2>&1 | tee "$OUT"
check 'most hosts allowed \(2\)'
