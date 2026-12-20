#!/usr/bin/env bash
# fix-tunnel-offload.sh: turn UDP tunnel segmentation offload off on the hub and the Ready spokes.
# Seen on 2026-12-18 on Ubuntu 26.04 (QEMU 10.2.1, kernel 7.0): guests on a spoke answered ping, but
# downloads stood still (0 KB/s, 12 MB/s after this), because bulk TCP from the hub goes through the
# Geneve tunnel. The setting is lost when a VM restarts, so vdc.sh and the tests run this again.
# It changes only the running VMs, not the kit. Run on the hub host:
#   sudo provider/fix-tunnel-offload.sh
set -u
cd "$(dirname "$(readlink -f "$0")")/.." || exit 1
[ "$(id -u)" = 0 ] || { echo "run as root: sudo $0" >&2; exit 1; }
K=${VDC_KIT:-vdc-cluster}/cluster.sh
rc=0
nodes=$($K hubctl nodes </dev/null | tr -d '\r' | awk '$4 == "Ready" {print $1}')
[ -n "$nodes" ] || { echo "tunnel offload: no Ready node" >&2; exit 1; }
for n in $nodes; do
  nic=eth0; [ "$n" = hub ] && nic=eth1          # the underlay NIC (cluster.conf)
  if $K hubctl exec "$n" ethtool -K $nic tx-udp_tnl-segmentation off tx-udp_tnl-csum-segmentation off </dev/null >/dev/null 2>&1
  then echo "tunnel offload off on $n"
  else echo "warning: could not turn tunnel offload off on $n ($nic)" >&2; rc=1; fi
done
exit $rc
