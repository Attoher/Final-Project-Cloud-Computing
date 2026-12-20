#!/usr/bin/env bash
# orphans.sh: find guests that a spoke still has but the hub no longer has there, and remove them.
# Run on the hub host, as root, from anywhere:
#
#   ./orphans.sh            list them (dry run)
#   ./orphans.sh --apply    remove them, with the kit's own lab-guest del on the spoke
#   option: --tenant T      only T's container hosts (ctr-T-N), not what others left
#
# Why: when a laptop is lost, its guests are deleted through the API while its spokes are off
# (runbook: recover after a laptop is lost). The hub forgets them, but the spokes still hold the
# stopped domains and their disks. When the laptop comes back, a new guest with the same name on
# that spoke fails ("guest NAME already exists"), and the container add-on reuses host names
# (ctr-<tenant>-N), so the next scale-up can fail exactly there.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
KIT=${VDC_KIT:-$HERE/../../vdc-cluster}
K="$KIT/cluster.sh"
[ -x "$K" ] || { echo "no kit at $KIT (set VDC_KIT)" >&2; exit 1; }
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
APPLY=0 TENANT=""
while [ $# -gt 0 ]; do
  case $1 in
    --apply) APPLY=1 ;;
    --tenant) TENANT=${2:?--tenant takes a name}; shift ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
  shift
done

# name and node: a guest recreated under the same name on another spoke leaves an orphan too
known=$("$K" hubctl vms | tr -d '\r' | awk 'NR>1 {print $1 "@" $3}')
[ -n "$known" ] || "$K" hubctl vms >/dev/null || { echo "the hub does not answer" >&2; exit 1; }
nodes=$("$K" hubctl nodes | awk 'NR>1 && $4=="Ready" {print $1}')
found=0 rc=0
for n in $nodes; do
  for g in $("$K" hubctl exec "$n" lab-guest list 2>/dev/null | awk '{print $1}'); do
    case $g in "ctr-$TENANT-"*) ;; *) [ -z "$TENANT" ] || continue ;; esac
    printf '%s\n' "$known" | grep -qxF "$g@$n" && continue
    found=1
    if [ "$APPLY" = 1 ]; then
      if "$K" hubctl exec "$n" lab-guest del "$g" >/dev/null 2>&1; then echo "  $n  $g  removed"
      else echo "  $n  $g  FAILED to remove"; rc=1; fi
    else
      echo "  $n  $g  orphan (on the spoke, but not there for the hub)"
    fi
  done
done
[ "$found" = 1 ] || echo "no orphan guests on the Ready spokes"
notready=$("$K" hubctl nodes | awk 'NR>1 && $4!="Ready" {printf "%s ", $1}')
[ -n "$notready" ] && echo "not checked (not Ready): $notready- run again once a returning laptop's spokes are Ready"
[ "$found" = 1 ] && [ "$APPLY" = 0 ] && echo "dry run: add --apply to remove them"
exit $rc
