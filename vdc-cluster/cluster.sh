#!/usr/bin/env bash
# cluster.sh - lab PC side of vdc-cluster (run as root)
#
#   ./cluster.sh init                    SSH key + join token in state/; resets br-under, tap-hub, taps
#   ./cluster.sh build [hub|spoke]       Packer -> images/*.qcow2, with progress
#   ./cluster.sh up                      br-under + hub VM (main PC), follows its boot
#   ./cluster.sh spoke add [COUNT]       clone the spoke image, boot in parallel, follow the join
#   ./cluster.sh list                    VMs on this PC + cluster view from the hub
#   ./cluster.sh start|stop NAME|all     (start follows boot + join)
#   ./cluster.sh rm NAME                 evict from the hub, stop, delete the clone
#   ./cluster.sh console NAME            serial console (Ctrl-] to leave)
#   ./cluster.sh ssh NAME [CMD...]       any node, also ones on other PCs
#   ./cluster.sh hubctl ARGS...          run hubctl on the hub
#   ./cluster.sh image add NAME FILE|URL [--type cloud-init|cirros|none] [--mem MB] [--disk SIZE] [--user LOGIN]
#                                        tenant base image -> the hub's catalog (FILE: uploaded from this PC)
#   ./cluster.sh images                  the catalog
#   ./cluster.sh capture NAME [FILTER]   tcpdump on a local VM's underlay tap
#   ./cluster.sh logs                    list everything in logs/
#   ./cluster.sh logs tail NAME          follow a VM's serial console log
#   ./cluster.sh logs collect [NAME|all] copy /var/log/lab etc. from nodes into logs/nodes/
#   ./cluster.sh logs commands [TOOL]    command journal: per-tool counts, or every TOOL call
#   ./cluster.sh update [all|hub|spokes] copy changed lab scripts into the running VMs (no rebuild)
#   ./cluster.sh edge up|down|status|sync  main PC: campus ports to the hub and guests, tenant routes
#
# after a reboot (README-remote-autostart.md):
#   ./cluster.sh boot                    start what ran before: underlay, hub, spokes, edge, cloud API
#   ./cluster.sh shutdown                power everything off cleanly; boot brings it back
#   ./cluster.sh autostart on|off|status boot/shutdown from a systemd unit at power on/off
#
# placement of guests (README-scheduler.md):
#   ./cluster.sh sched list|log|input|check   what the hub's scheduler has, did, would get
#   ./cluster.sh sched install FILE [POLICY]  a placement plug-in: checked, kept in the kit, on the hub
#   ./cluster.sh sched remove POLICY
#   ./cluster.sh sched mode off|shadow|active shadow: log the policy's choice, place by the built-in rule
#
# cloud API (cloud/, main PC): NIST CCRA REST API for providers, tenants and auditors
#   ./cluster.sh cloud install [--dev]   own Python environment, Redis, cloudflared, secrets in state/cloud/
#   ./cluster.sh cloud start|stop|restart|status
#   ./cluster.sh cloud logs [redis|api|worker|meter]
#   ./cluster.sh cloud admin             the provider login
#   ./cluster.sh cloud enable|disable    run it under systemd (survives reboots)
#   ./cluster.sh cloud test              the API's test suite (stand-in hub, no cluster needed)
#
# multi-PC:
#   ./cluster.sh host init ID [NIC]      this PC's identity -> host.conf (ID 1 = main PC)
#   ./cluster.sh host init ID --wg ADDR  a PC on another subnet: WireGuard to the main PC at ADDR
#   ./cluster.sh host show
#   ./cluster.sh host export [FILE] [--remote ID]  bundle for another PC: kit + spoke image + token
#                                        + key (--remote: plus PC ID's WireGuard key)
#   ./cluster.sh host remote add|del ID | list   main PC: the PCs that join through WireGuard
#   ./cluster.sh mtu-check [IP]          do UNDERLAY_MTU frames reach IP (default: the hub)?
#   ./cluster.sh net-up | net-down       just the underlay bridge (+ uplink NIC)
#
# Everything this script prints is also appended to logs/cluster.log; every provisioning
# tool it runs (qemu, qemu-img, ip, packer, ...) is journaled in logs/commands/<tool>.log.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
KIT=$PWD
# temporary files stay in the kit folder too (state/tmp, git-ignored)
mkdir -p "$KIT/state/tmp" 2>/dev/null && export TMPDIR=$KIT/state/tmp
# shellcheck source=cluster.conf
. ./cluster.conf
HOST_ID=1 HOST_ROLE=main UPLINK_NIC="" WG_ENDPOINT=""
# shellcheck disable=SC1091
if [ -f host.conf ]; then . ./host.conf; fi
ST=$KIT/state
VMS=$ST/vms
KEY=$ST/id_lab
LOGS=$KIT/logs
: "${JOIN_TIMEOUT:=300}" "${IP_MODE:=static}"
NET_BASE=${UNDERLAY_NET%.*.*}          # 10.20

die() { echo "error: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || die "run as root: sudo $0 ${ARGS[*]}"; }
# -F /dev/null: ignore ~/.ssh/config (and leave ~/.ssh alone): only the lab key, no known_hosts
SSH_OPTS=(-F /dev/null -i "$KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=5)
lab_ssh()   { local ip=$1; shift; ssh "${SSH_OPTS[@]}" "root@$ip" "$@"; }
lab_ssh_t() { local ip=$1; shift; ssh -t "${SSH_OPTS[@]}" "root@$ip" "$@"; }
hub() { lab_ssh "$HUB_IP" "$@"; }
pid_of() { local p=$VMS/$1.pid; [ -f "$p" ] && kill -0 "$(cat "$p")" 2>/dev/null && cat "$p"; }
running() { pid_of "$1" >/dev/null; }
vm_names() { local f; for f in "$VMS"/*.env; do [ -e "$f" ] && basename "$f" .env; done | sort -V; }
vm_role() { sed -n 's/^ROLE=//p' "$VMS/$1.env"; }
# what should run after a reboot ('boot'): WANT= in each VM's env, state/<edge|cloud>.want.
# 'start'/'up' say up, 'stop' says down; 'shutdown' (KEEP_WANT=1) leaves them as they are.
vm_wanted() { ! grep -qx 'WANT=down' "$VMS/$1.env" 2>/dev/null; }
vm_want() {   # NAME up|down
  [ "${KEEP_WANT:-0}" = 1 ] || [ ! -f "$VMS/$1.env" ] && return 0
  sed -i '/^WANT=/d' "$VMS/$1.env"; echo "WANT=$2" >>"$VMS/$1.env"
}
want_set() { [ "${KEEP_WANT:-0}" = 1 ] || { mkdir -p "$ST"; echo "$2" >"$ST/$1.want"; }; }
want_get() { cat "$ST/$1.want" 2>/dev/null || true; }
elapsed() { printf '%d:%02d' $(($1 / 60)) $(($1 % 60)); }
step() { LAB_STEP=$*; export LAB_STEP; }     # "why" of the next commands, in the journal
spoke_name() { printf 'hv%d%02d' "$HOST_ID" "$1"; }
spoke_mac() { printf '52:54:00:21:%02x:%02x' "$HOST_ID" "$1"; }
spoke_ip() { echo "$NET_BASE.$HOST_ID.$((100 + $1))"; }   # hv203 = 10.20.2.103
host_ip() { echo "$NET_BASE.$1.1"; }

# mirror this run's output into logs/cluster.log (timestamped)
start_log() {
  mkdir -p "$LOGS/vm" "$LOGS/build" "$LOGS/nodes"
  printf '\n%s ==== cluster.sh %s  (host %s, %s) ====\n' "$(date '+%F %T')" "$*" "$HOST_ID" "$HOST_ROLE" \
    >>"$LOGS/cluster.log"
  exec > >(while IFS= read -r l; do
             printf '%s\n' "$l"
             printf '%s %s\n' "$(date +%T)" "$l" >>"$LOGS/cluster.log"
           done) 2>&1
  LOGPID=$!
  trap 'exec >&- 2>&-; wait "$LOGPID" 2>/dev/null || true' EXIT
}

# command journal: provisioning tools run through lab-trace (logs/commands/<tool>.log)
trace_setup() {   # CONTEXT
  : "${TRACE:=changes}" "${TRACE_OUTPUT:=no}"
  export TRACE TRACE_OUTPUT
  [ "$TRACE" != off ] || return 0
  "$KIT/common/rootfs/usr/local/lib/lab/lab-trace" --install "$ST/trace.d" >/dev/null
  PATH=$ST/trace.d:$PATH LAB_TRACE_DIR=$LOGS/commands LAB_TRACE_HOST=pc$HOST_ID LAB_TRACE_CTX="cluster.sh $*"
  export PATH LAB_TRACE_DIR LAB_TRACE_HOST LAB_TRACE_CTX
}

check_host() {
  [[ $HOST_ID =~ ^[0-9]+$ ]] && [ "$HOST_ID" -ge 1 ] && [ "$HOST_ID" -le 254 ] || die "HOST_ID must be 1..254 (host.conf)"
  case $HOST_ROLE in main|worker) ;; *) die "HOST_ROLE must be main or worker (host.conf)" ;; esac
  case $IP_MODE in static|dhcp) ;; *) die "IP_MODE must be static or dhcp (cluster.conf)" ;; esac
  if [ "$IP_MODE" = static ] && [ "$UNDERLAY_PREFIX" != 16 ]; then
    die "IP_MODE=static uses the 10.x.<host>.<spoke> plan and needs UNDERLAY_PREFIX=16"
  fi
  if [ -n "$WG_ENDPOINT" ]; then
    [ "$HOST_ROLE" = worker ] || die "WG_ENDPOINT (host.conf) is for remote PCs; the main PC is the other end"
    [ -z "$UPLINK_NIC" ] || die "host.conf has both UPLINK_NIC and WG_ENDPOINT: a PC joins either by switch or by WireGuard"
  fi
}

# ---------------------------------------------------------------- underlay
# With br_netfilter loaded (Docker, ufw, libvirt on the lab PC) frames switched between
# two ports of br-under also pass the iptables FORWARD chain, and Docker's DROP policy
# silently kills VM-to-VM traffic while lab PC <-> VM still works. Allow the underlay.
bridge_fw_allow() {
  local t
  [ "$(cat /proc/sys/net/bridge/bridge-nf-call-iptables 2>/dev/null || echo 0)" = 1 ] || return 0
  for t in iptables ip6tables; do
    command -v "$t" >/dev/null 2>&1 || continue
    "$t" -C FORWARD -i "$UNDERLAY_BR" -o "$UNDERLAY_BR" -j ACCEPT 2>/dev/null && continue
    step "host firewall: let frames between VMs on $UNDERLAY_BR through ($t FORWARD)"
    "$t" -I FORWARD 1 -i "$UNDERLAY_BR" -o "$UNDERLAY_BR" -j ACCEPT -m comment --comment vdc-cluster ||
      echo "warning: could not add the $t FORWARD rule for $UNDERLAY_BR: VMs may not reach each other"
  done
}
bridge_fw_remove() {
  local t
  for t in iptables ip6tables; do
    command -v "$t" >/dev/null 2>&1 || continue
    while "$t" -D FORWARD -i "$UNDERLAY_BR" -o "$UNDERLAY_BR" -j ACCEPT -m comment --comment vdc-cluster 2>/dev/null; do :; done
  done
}

# (re)initialise tap-NAME: a stopped VM's tap is deleted and created fresh (no stale
# master/MTU/state); a running VM keeps its tap (QEMU holds it) but is re-attached.
tap_init() {   # NAME
  local n=$1 t=tap-$1
  if running "$n"; then
    if ! ip link show "$t" >/dev/null 2>&1; then
      echo "  $n  warning: running but $t is gone: restart it (./cluster.sh stop $n; ./cluster.sh start $n)"; return 0
    fi
    step "$t: re-attach running $n to $UNDERLAY_BR"
  else
    step "$t: fresh underlay port for $n on $UNDERLAY_BR"
    ip link del "$t" 2>/dev/null || true
    ip tuntap add dev "$t" mode tap
  fi
  ip link set "$t" mtu "$UNDERLAY_MTU" master "$UNDERLAY_BR" up
  echo "  $t  mtu $UNDERLAY_MTU, port of $UNDERLAY_BR$(running "$n" && echo " ($n running)")"
}

# the underlay's own route: the kernel drops it when an address on br-under is removed, and
# without it nothing can be routed via the hub
underlay_route() {
  ip route replace "$UNDERLAY_NET/$UNDERLAY_PREFIX" dev "$UNDERLAY_BR" proto kernel scope link src "$LABPC_IP"
}

cmd_net_up() {
  step "underlay switch: Linux bridge $UNDERLAY_BR with this PC's address"
  ip link show "$UNDERLAY_BR" >/dev/null 2>&1 || ip link add "$UNDERLAY_BR" type bridge
  ip link set "$UNDERLAY_BR" mtu "$UNDERLAY_MTU" up
  ip addr replace "$LABPC_IP/$UNDERLAY_PREFIX" dev "$UNDERLAY_BR"
  underlay_route
  if [ -n "$UPLINK_NIC" ]; then
    local parent=${UPLINK_NIC%%.*} vid
    step "uplink $UPLINK_NIC into $UNDERLAY_BR: joins the other PCs' underlay"
    ip link show "$parent" >/dev/null 2>&1 || die "UPLINK_NIC: no interface $parent"
    if [ "$parent" != "$UPLINK_NIC" ] && ! ip link show "$UPLINK_NIC" >/dev/null 2>&1; then
      vid=${UPLINK_NIC#*.}
      [[ $vid =~ ^[0-9]+$ ]] || die "UPLINK_NIC: VLAN id in $UPLINK_NIC must be a number"
      ip link add link "$parent" name "$UPLINK_NIC" type vlan id "$vid"
    fi
    if [ -n "$(ip -4 -o addr show dev "$UPLINK_NIC")" ]; then
      die "$UPLINK_NIC has an IPv4 address: use a dedicated NIC or a VLAN (UPLINK_NIC=$parent.<vid>)"
    fi
    ip link set "$parent" mtu "$UNDERLAY_MTU" up 2>/dev/null ||
      echo "warning: $parent refuses MTU $UNDERLAY_MTU (see mtu-check)"
    ip link set "$UPLINK_NIC" mtu "$UNDERLAY_MTU" up 2>/dev/null || true
    ip link set "$UPLINK_NIC" master "$UNDERLAY_BR"
    echo "uplink $UPLINK_NIC bridged into $UNDERLAY_BR"
  fi
  wg_up
  bridge_fw_allow
  echo "$UNDERLAY_BR up: $LABPC_IP/$UNDERLAY_PREFIX mtu $UNDERLAY_MTU"
  local other
  other=$(ip -4 -o addr show dev "$UNDERLAY_BR" 2>/dev/null | awk -v me="$LABPC_IP" '{split($4, a, "/"); if (a[1] != me) printf "%s ", $4}')
  if [ -n "$other" ]; then
    echo "warning: $UNDERLAY_BR also has $other- the hub only trusts $LABPC_IP; remove with: ip addr del <addr> dev $UNDERLAY_BR" >&2
  fi
}

cmd_net_down() {
  step "remove the underlay bridge"
  if [ -n "$UPLINK_NIC" ] && [ "${UPLINK_NIC%%.*}" != "$UPLINK_NIC" ]; then ip link del "$UPLINK_NIC" 2>/dev/null || true; fi
  wg_down
  ip link del "$UNDERLAY_BR" 2>/dev/null || true
  bridge_fw_remove
  edge_clear
  ip route flush proto "$EDGE_RT_PROTO" 2>/dev/null || true
  edge_forward_restore
  echo "$UNDERLAY_BR removed"
}

cmd_mtu_check() {
  local t=${1:-$HUB_IP} s=$((UNDERLAY_MTU - 28))
  step "MTU probe: $UNDERLAY_MTU-byte frames, don't fragment"
  if ! ping -c 1 -W 2 "$t" >/dev/null 2>&1; then
    echo "mtu-check: $t does not answer ping at all (cabling, UPLINK_NIC, VLAN, is it up?)"; return 1
  fi
  if ping -c 2 -W 2 -M "do" -s "$s" "$t" >/dev/null 2>&1; then
    echo "mtu-check: $UNDERLAY_MTU-byte frames reach $t: ok"; return 0
  fi
  echo "mtu-check: small pings reach $t, $UNDERLAY_MTU-byte frames are dropped."
  echo "  The switch or a NIC on the path does not pass frames > 1500. Either enable jumbo"
  echo "  frames there, or set UNDERLAY_MTU=1500 TENANT_MTU=1450 in cluster.conf on EVERY PC"
  echo "  and rebuild the images (./cluster.sh build)."
  return 1
}

# ---------------------------------------------------------------- remote PCs (WireGuard)
# A PC on another campus subnet can't plug into the underlay switch. Its br-under is joined to
# the main PC's br-under through a VXLAN port carried inside WireGuard instead:
#
#   remote PC  br-under - vdc-vx1 = vdc-wg ==(UDP WG_PORT over campus)== vdc-wg = vdc-vx<ID> - br-under  main PC
#
# To the hub and the spokes it is the same underlay as with UPLINK_NIC: same addresses, same
# join. Tunnel addresses are WG_NET.<host ID> (main PC .1). Keys are in state/wg/pc<ID>.key|.pub;
# the main PC makes each remote PC's key pair, keeps its public key as a peer, and puts the
# private key into that PC's host bundle (host export FILE --remote ID).
: "${WG_PORT:=45820}" "${WG_NET:=10.19.0}" "${WG_KEEPALIVE:=25}"
WG_IF=vdc-wg
WG_DIR=$ST/wg
VX_PORT=4789
wg_ip() { echo "$WG_NET.$1"; }
wg_mtu() { echo $((UNDERLAY_MTU + 100)); }   # a whole underlay frame + VXLAN; campus may fragment the outer packet
wg_need() {
  command -v wg >/dev/null || die "the WireGuard tools are missing on this PC: apt install wireguard-tools"
}
wg_peers() {   # host IDs of the remote PCs known on the main PC
  local f id
  for f in "$WG_DIR"/pc*.pub; do
    [ -e "$f" ] || continue
    id=${f##*/pc}; id=${id%.pub}
    if [ "$id" != 1 ]; then echo "$id"; fi
  done | sort -n
}
wg_keypair() {   # ID -> state/wg/pc<ID>.key + .pub (an existing key is kept)
  mkdir -p "$WG_DIR"; chmod 700 "$WG_DIR"
  if [ ! -s "$WG_DIR/pc$1.key" ]; then
    step "WireGuard key pair for PC $1"
    (umask 077; wg genkey >"$WG_DIR/pc$1.key")
  fi
  wg pubkey <"$WG_DIR/pc$1.key" >"$WG_DIR/pc$1.pub"
}
wg_dev() {   # vdc-wg: the kernel's WireGuard, or wireguard-go where the kernel has none
  local i
  ip link show "$WG_IF" >/dev/null 2>&1 && return 0
  step "WireGuard interface $WG_IF"
  if ip link add "$WG_IF" type wireguard 2>/dev/null; then return 0; fi
  command -v wireguard-go >/dev/null ||
    die "this kernel has no WireGuard module: use Linux 5.6 or newer, or apt install wireguard-go"
  mkdir -p "$LOGS"
  rm -f "/run/wireguard/$WG_IF.sock"          # left over from a wireguard-go that was killed
  LOG_LEVEL=error wireguard-go "$WG_IF" >>"$LOGS/wireguard.log" 2>&1 ||
    die "wireguard-go did not start (logs/wireguard.log)"
  for i in $(seq 20); do ip link show "$WG_IF" >/dev/null 2>&1 && break; sleep 0.2; done
  ip link show "$WG_IF" >/dev/null 2>&1 || die "wireguard-go did not create $WG_IF (logs/wireguard.log)"
  echo "  $WG_IF  userspace WireGuard (wireguard-go): this kernel has no WireGuard module"
}
vx_port() {   # NAME VNI LOCAL REMOTE: a port of br-under whose frames go to REMOTE inside vdc-wg
  local n=$1 cur
  cur=$(ip -d -o link show "$n" 2>/dev/null || true)
  # field by field: some iproute2 builds (Ubuntu) print extra fields in between
  if ! { grep -q "vxlan id $2 " <<<"$cur" && grep -q " remote $4 " <<<"$cur" && grep -q " local $3 " <<<"$cur" &&
         grep -q " dev $WG_IF " <<<"$cur"; }; then
    step "VXLAN port $n of $UNDERLAY_BR: underlay frames to $4 inside $WG_IF (VNI $2)"
    ip link del "$n" 2>/dev/null || true
    ip link add "$n" type vxlan id "$2" local "$3" remote "$4" dstport "$VX_PORT" dev "$WG_IF"
  fi
  step "$n: port of $UNDERLAY_BR, MTU $UNDERLAY_MTU"
  ip link set "$n" mtu "$UNDERLAY_MTU" master "$UNDERLAY_BR" up
}
# the PC's own firewall (ufw, firewalld: INPUT policy DROP) would drop the tunnel
WG_FW_RULES=("-i $WG_IF -p udp --dport $VX_PORT")
wg_fw_allow() {
  local r rules=("${WG_FW_RULES[@]}")
  command -v iptables >/dev/null || return 0
  if [ "$HOST_ROLE" = main ]; then rules+=("-p udp --dport $WG_PORT"); fi
  for r in "${rules[@]}"; do
    # shellcheck disable=SC2086
    iptables -C INPUT $r -m comment --comment vdc-cluster -j ACCEPT 2>/dev/null && continue
    step "host firewall: let the remote-PC tunnel in (iptables INPUT $r)"
    # shellcheck disable=SC2086
    iptables -I INPUT 1 $r -m comment --comment vdc-cluster -j ACCEPT ||
      echo "warning: could not add the iptables INPUT rule '$r': the firewall may block the tunnel"
  done
}
wg_fw_remove() {
  local r
  command -v iptables >/dev/null || return 0
  for r in "${WG_FW_RULES[@]}" "-p udp --dport $WG_PORT"; do
    # shellcheck disable=SC2086
    while iptables -D INPUT $r -m comment --comment vdc-cluster -j ACCEPT 2>/dev/null; do :; done
  done
}
vx_ports() { ip -o link show 2>/dev/null | awk -F': ' '{sub(/@.*/, "", $2); if ($2 ~ /^vdc-vx/) print $2}'; }

wg_up() {   # main PC: a peer + VXLAN port per remote PC; remote PC: its tunnel to the main PC
  local id ids pub want=" " p n ep
  if [ "$HOST_ROLE" = main ]; then
    ids=$(wg_peers | tr '\n' ' ')
    if [ -z "$ids" ]; then wg_down; return 0; fi
    wg_need; wg_keypair 1; wg_dev
    step "WireGuard on the main PC: UDP $WG_PORT for the remote PCs"
    wg set "$WG_IF" listen-port "$WG_PORT" private-key "$WG_DIR/pc1.key"
    ip addr replace "$(wg_ip 1)/24" dev "$WG_IF"
    ip link set "$WG_IF" mtu "$(wg_mtu)" up
    for id in $ids; do
      pub=$(cat "$WG_DIR/pc$id.pub"); want="$want$pub "
      wg set "$WG_IF" peer "$pub" allowed-ips "$(wg_ip "$id")/32"
      vx_port "vdc-vx$id" "$id" "$(wg_ip 1)" "$(wg_ip "$id")"
    done
    # peers and ports of PCs removed with 'host remote del'
    for p in $(wg show "$WG_IF" peers); do
      case $want in *" $p "*) ;; *) step "drop the WireGuard peer of a removed PC"; wg set "$WG_IF" peer "$p" remove ;; esac
    done
    for n in $(vx_ports); do
      case " $ids " in *" ${n#vdc-vx} "*) ;; *) step "remove $n (PC removed)"; ip link del "$n" ;; esac
    done
    wg_fw_allow
    echo "$WG_IF up: $(wg_ip 1), UDP $WG_PORT, remote PC(s): ${ids% }"
  elif [ -n "$WG_ENDPOINT" ]; then
    wg_need
    [ -s "$WG_DIR/pc$HOST_ID.key" ] && [ -s "$WG_DIR/pc1.pub" ] ||
      die "state/wg/pc$HOST_ID.key or state/wg/pc1.pub missing: get this PC's bundle from the main PC (host export FILE --remote $HOST_ID)"
    ep=$WG_ENDPOINT
    case $ep in *:*) ;; *) ep=$ep:$WG_PORT ;; esac
    wg_dev
    step "WireGuard to the main PC at $ep"
    wg set "$WG_IF" private-key "$WG_DIR/pc$HOST_ID.key" peer "$(cat "$WG_DIR/pc1.pub")" \
      endpoint "$ep" allowed-ips "$(wg_ip 1)/32" persistent-keepalive "$WG_KEEPALIVE"
    ip addr replace "$(wg_ip "$HOST_ID")/24" dev "$WG_IF"
    ip link set "$WG_IF" mtu "$(wg_mtu)" up
    vx_port vdc-vx1 "$HOST_ID" "$(wg_ip "$HOST_ID")" "$(wg_ip 1)"
    wg_fw_allow
    echo "$WG_IF up: $(wg_ip "$HOST_ID") -> main PC $ep"
  fi
}

wg_down() {
  local n
  for n in $(vx_ports); do step "remove $n"; ip link del "$n"; done
  if ip link show "$WG_IF" >/dev/null 2>&1; then step "remove $WG_IF"; ip link del "$WG_IF"; fi
  wg_fw_remove
}

wg_ago() {   # EPOCH -> "12s ago" / never
  local t=$1 d
  [ "${t:-0}" -gt 0 ] 2>/dev/null || { echo never; return; }
  d=$(( $(date +%s) - t ))
  if [ "$d" -lt 120 ]; then echo "${d}s ago"; elif [ "$d" -lt 7200 ]; then echo "$((d / 60))m ago"; else echo "$((d / 3600))h ago"; fi
}
wg_list() {   # the remote PCs, as the main PC sees them
  local id pub line ep
  printf '%-4s %-12s %-12s %-24s %-10s %s\n' PC UNDERLAY TUNNEL ENDPOINT HANDSHAKE 'RX / TX'
  for id in $(wg_peers); do
    pub=$(cat "$WG_DIR/pc$id.pub")
    line=$(wg show "$WG_IF" dump 2>/dev/null | awk -v p="$pub" '$1 == p' || true)
    # shellcheck disable=SC2086
    set -- $line
    ep=${3:-none}
    case $ep in *none*) ep=- ;; esac
    printf '%-4s %-12s %-12s %-24s %-10s %s\n' "$id" "$(host_ip "$id")" "$(wg_ip "$id")" "$ep" \
      "$(wg_ago "${5:-0}")" "$(numfmt --to=iec "${6:-0}" 2>/dev/null || echo "${6:-0}") / $(numfmt --to=iec "${7:-0}" 2>/dev/null || echo "${7:-0}")"
  done
  ip link show "$WG_IF" >/dev/null 2>&1 || echo "($WG_IF is down: ./cluster.sh net-up)"
}
uplink_text() {
  if [ -n "$WG_ENDPOINT" ]; then echo "WireGuard to $WG_ENDPOINT"
  elif [ "$HOST_ROLE" = main ] && [ -n "$(wg_peers)" ]; then echo "${UPLINK_NIC:-none}, WireGuard for PC(s) $(wg_peers | tr '\n' ' ')"
  else echo "${UPLINK_NIC:-none}"; fi
}

# ---------------------------------------------------------------- VMs
vm_create() {   # NAME ROLE MAC MEM CPUS [IP]
  local n=$1 role=$2 base
  base=$(readlink -f "images/$role.qcow2")
  [ -f "$base" ] || die "images/$role.qcow2 missing (./cluster.sh build $role, or host export from the main PC)"
  [ -s "$ST/token" ] || die "state/token missing (main PC: ./cluster.sh init, other PCs: host bundle)"
  mkdir -p "$VMS"
  step "disk of $n: $CLONE clone of images/$role.qcow2"
  if [ "$CLONE" = full ]; then
    cp --sparse=always "$base" "$VMS/$n.qcow2"
  else
    qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$VMS/$n.qcow2"
  fi
  printf 'ROLE=%s\nMAC=%s\nMEM=%s\nCPUS=%s\nUUID=%s\nHOST_ID=%s\nIP=%s\n' \
    "$role" "$3" "$4" "$5" "$(cat /proc/sys/kernel/random/uuid)" "$HOST_ID" "${6:-}" >"$VMS/$n.env"
  echo "  $n  disk   $CLONE clone of images/$role.qcow2"
}

declare -A OFF=()   # console log size before boot: only newer lines count as progress
mark_offset() { local f=$LOGS/vm/$1.console.log; OFF[$1]=$( [ -f "$f" ] && stat -c %s "$f" || echo 0); }

vm_start() {   # NAME
  local n=$1 ROLE MAC MEM CPUS UUID HOST_ID IP="" qlog
  if running "$n"; then echo "  $n  already running"; return 1; fi
  [ -f "$VMS/$n.env" ] || die "no VM $n"
  # shellcheck disable=SC1090
  . "$VMS/$n.env"
  mkdir -p "$LOGS/vm"
  qlog=$LOGS/vm/$n.qemu.log
  mark_offset "$n"
  ip link show "$UNDERLAY_BR" >/dev/null 2>&1 || cmd_net_up
  tap_init "$n" >/dev/null
  local accel=(-machine "q35,accel=kvm" -cpu host)
  [ -w /dev/kvm ] || { accel=(-machine "q35,accel=tcg" -cpu max); echo "  $n  warning: no KVM on this PC, runs on TCG (slow)"; }
  local nics=()
  if [ "$ROLE" = hub ]; then   # eth0 = uplink (user-net), eth1 = underlay
    nics+=(-netdev "user,id=up0" -device "virtio-net-pci,netdev=up0")
  fi
  nics+=(-netdev "tap,id=u0,ifname=tap-$n,script=no,downscript=no"
         -device "virtio-net-pci,netdev=u0,mac=$MAC,host_mtu=$UNDERLAY_MTU")
  local addr=()   # static mode: the spoke's lab-net reads its address from here
  if [ "$ROLE" = spoke ] && [ "$IP_MODE" = static ] && [ -n "$IP" ]; then
    addr=(-smbios "type=11,value=lab.ip=$IP/$UNDERLAY_PREFIX")
  fi
  printf '%s starting %s\n' "$(date '+%F %T')" "$n" >>"$qlog"
  step "boot $n ($ROLE): CPU, RAM, disk, NICs, SMBIOS identity, serial console"
  if ! qemu-system-x86_64 -name "$n" -uuid "$UUID" "${accel[@]}" -smp "$CPUS" -m "$MEM" \
      -drive "file=$VMS/$n.qcow2,if=virtio,format=qcow2" "${nics[@]}" \
      -smbios "type=11,value=lab.hub=$HUB_IP" \
      -smbios "type=11,value=lab.token=$(cat "$ST/token")" \
      -smbios "type=11,value=lab.name=$n" "${addr[@]}" \
      -chardev "socket,id=ser0,path=$VMS/$n.serial,server=on,wait=off,logfile=$LOGS/vm/$n.console.log,logappend=on" \
      -serial chardev:ser0 -display none \
      -monitor "unix:$VMS/$n.mon,server=on,wait=off" \
      -daemonize -pidfile "$VMS/$n.pid" 2>>"$qlog"; then
    tail -n 5 "$qlog" | sed 's/^/      | /'
    die "QEMU failed to start $n (log: $qlog)"
  fi
  echo "  $n  start  QEMU pid $(cat "$VMS/$n.pid"), tap-$n, $MAC, ${IP:-DHCP}"
}

vm_stop() {   # NAME
  local n=$1 i
  if ! running "$n"; then echo "  $n  not running"; ip link del "tap-$n" 2>/dev/null || true; return; fi
  step "power off $n: ACPI button via the QEMU monitor"
  echo system_powerdown | socat - "UNIX-CONNECT:$VMS/$n.mon" >/dev/null 2>&1 || true
  for i in $(seq 60); do running "$n" || break; sleep 1; done
  if running "$n"; then kill "$(pid_of "$n")"; sleep 1; echo "  $n  did not power off, killed"; fi
  step "remove tap-$n"
  ip link del "tap-$n" 2>/dev/null || true
  echo "  $n  stopped"
}

# ---------------------------------------------------------------- progress
# Boot/join stages, recognised in the serial console log: "regex@@label" (\1 = detail).
# The VMs print "LAB: ..." lines (lab-agent, hubctl, lab-api) to their console for this.
SPOKE_STAGES=(
  'is starting up@@booting (OpenRC)'
  'LAB: address (.*)@@underlay \1'
  'LAB: agent started@@agent started'
  'LAB: joining hub ([0-9.]+)@@join request -> hub \1'
  'LAB: joined as ([a-z0-9]+ \([0-9.]+\))@@joined as \1'
  'LAB: ready as (.*)@@tunnels + libvirt networks up: \1'
)
HUB_STAGES=(
  'is starting up@@booting (OpenRC)'
  'LAB: hub state ready(.*)@@hub state ready\1'
  'LAB: hub API listening on ([0-9.:]+)@@join API listening on \1'
)
declare -A T0=() TEND=() CUR=() RESULT=() NODE=() WARNED=()

console_text() {   # NAME -> console output since OFF[NAME], without CR and colour codes
  local f=$LOGS/vm/$1.console.log
  [ -f "$f" ] || return 0
  tail -c +"$(( ${OFF[$1]:-0} + 1 ))" "$f" | tr -d '\r' | sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g'
}

progress() {   # NAME STEP TOTAL TEXT
  local bar
  bar=$(printf '%*s' "$2" '' | tr ' ' '#')$(printf '%*s' $(($3 - $2)) '' | tr ' ' '.')
  printf '  %5s  %-7s [%s] %d/%d  %s\n' "$(elapsed $((SECONDS - T0[$1])))" "$1" "$bar" "$2" "$3" "$4"
}

finish() { RESULT[$1]=$2; TEND[$1]=$SECONDS; }

watch_boot() {   # NAME...  follow boot + join of these VMs until Ready or JOIN_TIMEOUT
  local n role text i hi re label line total pending view viewed rc=0
  local -a stages
  for n in "$@"; do T0[$n]=$SECONDS; CUR[$n]=0; RESULT[$n]=""; done
  echo "following $* (serial logs: logs/vm/<name>.console.log; Ctrl-C only stops watching)"
  while :; do
    pending=0 viewed=0 view=""
    for n in "$@"; do
      [ -z "${RESULT[$n]}" ] || continue
      pending=1
      role=$(vm_role "$n")
      if [ "$role" = hub ]; then stages=("${HUB_STAGES[@]}"); else stages=("${SPOKE_STAGES[@]}"); fi
      total=$(( ${#stages[@]} + 1 ))
      text=$(console_text "$n")
      # highest stage reached; stages whose marker was missed are filled in
      hi=-1
      for i in "${!stages[@]}"; do re=${stages[$i]%%@@*}; if grep -qE "$re" <<<"$text"; then hi=$i; fi; done
      while [ "${CUR[$n]}" -le "$hi" ]; do
        i=${CUR[$n]}; re=${stages[$i]%%@@*}; label=${stages[$i]#*@@}
        line=$(sed -nE "s@.*${re}.*@${label}@p" <<<"$text" | tail -n 1)
        [ -n "$line" ] || line=${label//\\1/}
        progress "$n" $((i + 1)) "$total" "$line"
        CUR[$n]=$((i + 1))
      done
      # problems the VM reports, each once
      while IFS= read -r line; do
        [ -n "$line" ] && [ -z "${WARNED[$n/$line]:-}" ] || continue
        WARNED[$n/$line]=1
        printf '  %5s  %-7s  !  %s\n' "$(elapsed $((SECONDS - T0[$n])))" "$n" "$line"
      done < <(sed -nE 's/.*LAB: (.*(failed|refused|unreachable|waiting|no longer|not configured).*)/\1/p' <<<"$text")
      # last stage: confirmed by the hub
      if [ "${CUR[$n]}" -eq "${#stages[@]}" ]; then
        if [ "$role" = hub ]; then
          if hub hubctl nodes >/dev/null 2>&1; then
            progress "$n" "$total" "$total" "hubctl answers over SSH"; NODE[$n]=hub; finish "$n" ok
          fi
        else
          NODE[$n]=$(sed -nE 's/.*LAB: ready as ([a-z0-9]+).*/\1/p' <<<"$text" | tail -n 1)
          if [ "$viewed" = 0 ]; then view=$(hub hubctl nodes 2>/dev/null || true); viewed=1; fi
          if [ -n "${NODE[$n]}" ] && grep -Eq "^${NODE[$n]} .* Ready " <<<"$view"; then
            progress "$n" "$total" "$total" "Ready in hubctl nodes"; finish "$n" ok
          fi
        fi
      fi
      if [ -z "${RESULT[$n]}" ] && [ $((SECONDS - T0[$n])) -ge "$JOIN_TIMEOUT" ]; then
        finish "$n" timeout; rc=1
        echo "  $n: no further progress after ${JOIN_TIMEOUT}s. Last console lines:"
        console_text "$n" | grep -v '^[[:space:]]*$' | tail -n 8 | sed 's/^/      | /'
        echo "      full log: logs/vm/$n.console.log   inside: /var/log/lab/ (./cluster.sh logs collect $n)"
      fi
    done
    [ "$pending" = 1 ] || break
    sleep 1
  done
  echo
  printf '  %-8s %-8s %-8s %s\n' VM NODE RESULT TIME
  for n in "$@"; do
    printf '  %-8s %-8s %-8s %s\n' "$n" "${NODE[$n]:--}" "${RESULT[$n]}" "$(elapsed $((TEND[$n] - T0[$n])))"
  done
  return $rc
}

# ---------------------------------------------------------------- commands
cmd_init() {
  [ "$HOST_ROLE" = main ] || die "init runs on the main PC; this PC gets state/ from its host bundle"
  mkdir -p "$VMS" "$LOGS"
  step "lab SSH key (baked into the images)"
  if [ ! -f "$KEY" ]; then
    ssh-keygen -q -t ed25519 -N '' -C vdc-lab -f "$KEY"
    if ls "$KIT"/images/*.qcow2 >/dev/null 2>&1; then
      echo "WARNING: a NEW lab key was created, but images/ already holds images built with the old key."
      echo "         Those images will refuse SSH. Run: ./cluster.sh rm <each VM>; ./cluster.sh build; ./cluster.sh up"
    fi
  fi
  [ -s "$ST/token" ] || head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$ST/token"
  chmod 600 "$ST/token"
  echo "state/ ready (key: state/id_lab, join token: $(cat "$ST/token")), logs in logs/"
  # underlay of this PC: bridge, host-firewall rule, tap-hub and the taps of local VMs
  cmd_net_up
  local n
  for n in $( (echo hub; vm_names) | sort -u); do tap_init "$n"; done
}

hub_reachable() { hub true >/dev/null 2>&1; }

# why SSH to the hub fails: ping / port 22 / ssh's own error / key fingerprint
hub_diag() {
  echo "diagnosis for $HUB_IP:"
  if ping -c1 -W2 "$HUB_IP" >/dev/null 2>&1; then echo "  ping       ok"; else echo "  ping       FAILED (underlay/bridge problem)"; fi
  if timeout 3 bash -c ">/dev/tcp/$HUB_IP/22" 2>/dev/null; then echo "  tcp/22     open"
  else echo "  tcp/22     closed - sshd not running in the hub; see the console: tail -40 logs/vm/hub.console.log"; fi
  echo "  ssh error  $(ssh -i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=5 -o BatchMode=yes "root@$HUB_IP" true 2>&1 | grep -v '^Warning' | tail -n 1)"
  echo "  lab key    $(ssh-keygen -lf "$KEY.pub" 2>/dev/null | awk '{print $2}') (state/id_lab.pub, $(date -r "$KEY.pub" '+%F %T'))"
  [ -f "$KIT/images/hub.qcow2" ] && echo "  hub image  built $(date -r "$KIT/images/hub.qcow2" '+%F %T')"
  [ -f "$KIT/images/hub.qcow2" ] && [ "$KEY.pub" -nt "$KIT/images/hub.qcow2" ] &&
    echo "  >> the key is NEWER than the image: the image trusts an old key. Rebuild: ./cluster.sh rm hub; ./cluster.sh build; ./cluster.sh up"
  return 0
}

preflight_hub() {
  if [ "$HOST_ROLE" = main ] && ! running hub; then die "the hub is not running: ./cluster.sh up"; fi
  ip link show "$UNDERLAY_BR" >/dev/null 2>&1 || cmd_net_up
  bridge_fw_allow              # Docker may have started (and reset FORWARD) since net-up
  if ! hub_reachable; then
    if [ "$HOST_ROLE" = main ]; then hub_diag; die "hub VM runs but does not answer SSH (see diagnosis above)"; fi
    if [ -n "$WG_ENDPOINT" ]; then
      die "cannot reach the hub ($HUB_IP) from host $HOST_ID through WireGuard: main PC up and 'host remote list' there shows PC $HOST_ID? UDP $WG_PORT open towards $WG_ENDPOINT? ./cluster.sh host show"
    fi
    die "cannot reach the hub ($HUB_IP) from host $HOST_ID: main PC up? UPLINK_NIC=${UPLINK_NIC:-<none>} on the same switch/VLAN? try ./cluster.sh mtu-check"
  fi
  echo "hub $HUB_IP reachable"
  if [ "$HOST_ROLE" = worker ] && [ "${FORCE:-0}" != 1 ]; then
    cmd_mtu_check "$HUB_IP" || die "fix the MTU first (or FORCE=1 to try anyway)"
  fi
}

cmd_up() {
  [ "$HOST_ROLE" = main ] || die "the hub runs on the main PC; this is host $HOST_ID ($HOST_ROLE)"
  cmd_net_up
  if running hub; then
    echo "hub already running"; hub hubctl nodes || true
  else
    echo "== hub"
    [ -f "$VMS/hub.env" ] || vm_create hub hub 52:54:00:20:00:02 "$HUB_MEM" "$HUB_CPUS"
    vm_want hub up
    vm_start hub
    watch_boot hub
    echo; hub hubctl nodes
  fi
  # routes to the tenant subnets (staff access, Cloudflare tunnels) even without the campus forward
  if [ "${EDGE:-yes}" = yes ]; then echo; cmd_edge up; else edge_routes; fi
}

cmd_spoke_add() {
  local count=${1:-1} i id n ip new=()
  [[ $count =~ ^[0-9]+$ ]] && [ "$count" -ge 1 ] || die "COUNT must be a number >= 1"
  preflight_hub
  echo "== creating $count spoke(s) on host $HOST_ID"
  for ((i = 0; i < count; i++)); do
    id=1; while [ -e "$VMS/$(spoke_name "$id").env" ]; do id=$((id + 1)); done
    [ "$id" -le 99 ] || die "host $HOST_ID already has 99 spokes"
    n=$(spoke_name "$id")
    ip=""; if [ "$IP_MODE" = static ]; then ip=$(spoke_ip "$id"); fi
    vm_create "$n" spoke "$(spoke_mac "$id")" "$SPOKE_MEM" "$SPOKE_CPUS" "$ip"
    vm_start "$n"
    new+=("$n")
  done
  echo "== boot + join"
  local rc=0
  watch_boot "${new[@]}" || rc=$?
  echo; hub hubctl nodes || true
  return $rc
}

cmd_start() {   # NAME|all
  local n names hubs=() spokes=()
  if [ "$1" = all ]; then names=$(vm_names); else names=$1; fi
  for n in $names; do
    [ -f "$VMS/$n.env" ] || die "no VM $n"
    vm_want "$n" up
    if [ "$(vm_role "$n")" = hub ]; then hubs+=("$n"); else spokes+=("$n"); fi
  done
  if [ ${#hubs[@]} -gt 0 ]; then
    if vm_start hub; then watch_boot hub; fi
  fi
  local started=()
  for n in "${spokes[@]}"; do if vm_start "$n"; then started+=("$n"); fi; done
  [ ${#started[@]} -gt 0 ] || return 0
  if hub_reachable; then watch_boot "${started[@]}"
  else echo "hub not reachable: not following the join (./cluster.sh logs tail ${started[0]})"; fi
}

cmd_rm() {
  local n=$1 g
  [ -f "$VMS/$n.env" ] || die "no VM $n on this PC"
  if [ "$n" != hub ] && hub_reachable; then
    g=$(hub hubctl nodes | awk -v n="$n" '$1==n {print $5}')
    [ "${g:-0}" -eq 0 ] || die "$n still runs $g guest(s): ./cluster.sh hubctl vms"
  fi
  vm_stop "$n"                 # stop first, so the agent cannot re-join meanwhile
  if [ "$n" != hub ] && hub_reachable; then hub hubctl node del "$n" >/dev/null 2>&1 || true; fi
  rm -f "$VMS/$n".{qcow2,env,pid,serial,mon}
  echo "  $n  deleted (its logs stay in logs/vm/)"
}

cmd_list() {
  echo "host $HOST_ID ($HOST_ROLE), underlay $LABPC_IP, uplink $(uplink_text), addressing $IP_MODE"
  printf '%-8s %-6s %-18s %-14s %-8s %s\n' VM ROLE MAC IP STATE BOOT
  local n
  for n in $(vm_names); do
    # shellcheck disable=SC1090
    (IP=""; . "$VMS/$n.env"; [ "$ROLE" = hub ] && IP=$HUB_IP
     printf '%-8s %-6s %-18s %-14s %-8s %s\n' "$n" "$ROLE" "$MAC" "${IP:-dhcp}" \
      "$(running "$n" && echo running || echo stopped)" "$(vm_wanted "$n" && echo start || echo off)")
  done
  echo
  if hub_reachable; then hub hubctl nodes || true; else echo "(hub $HUB_IP not reachable over SSH)"; hub_diag; fi
}

# hub registry first; a VM of this PC that has not joined yet is still reachable at its own IP
node_ip() {
  local ip
  if [ "$1" = hub ]; then echo "$HUB_IP"; return; fi
  ip=$(hub hubctl node ip "$1" 2>/dev/null) && [ -n "$ip" ] && { echo "$ip"; return; }
  [ -f "$VMS/$1.env" ] && ip=$(sed -n 's/^IP=//p' "$VMS/$1.env") && [ -n "$ip" ] && { echo "$ip"; return; }
  return 1
}

cmd_logs() {
  case ${1:-} in
    "")
      [ -d "$LOGS" ] || { echo "no logs yet"; return; }
      echo "logs/ on host $HOST_ID:"
      find "$LOGS" -type f -printf '  %TY-%Tm-%Td %TH:%TM  %8s  %P\n' | sort -k4 ;;
    tail)
      [ -n "${2:-}" ] || die "usage: $0 logs tail NAME"
      [ -f "$LOGS/vm/$2.console.log" ] || die "no console log for $2 on this PC"
      exec tail -n 40 -F "$LOGS/vm/$2.console.log" ;;
    collect)
      local who=${2:-all} names n ip d
      if [ "$who" = all ]; then
        names="hub $(hub hubctl nodes 2>/dev/null | awk 'NR > 2 {print $1}')"
      else names=$who; fi
      for n in $names; do
        ip=$(node_ip "$n" 2>/dev/null) || { echo "  $n: unknown node"; continue; }
        d=$LOGS/nodes/$n; mkdir -p "$d"
        # shellcheck disable=SC2016
        if lab_ssh "$ip" 'cd /var/log && tar czf - $(ls -d lab messages libvirt 2>/dev/null)' | tar xzf - -C "$d"; then
          echo "  $n: $(find "$d" -type f | wc -l) file(s) -> logs/nodes/$n/"
        else
          echo "  $n: unreachable ($ip)"
        fi
      done ;;
    commands) show_commands "${2:-}" ;;
    *) die "usage: $0 logs [tail NAME | collect [NAME|all] | commands [TOOL]]" ;;
  esac
}

# command journals on this PC: logs/commands (this PC), logs/build/<role>-commands
# (image builds), logs/nodes/<name>/lab/commands (collected from VMs)
journal_dirs() {
  local d
  for d in "$LOGS/commands" "$LOGS"/build/*-commands "$LOGS"/nodes/*/lab/commands; do
    [ -d "$d" ] && echo "$d"
  done
}
journal_src() {   # DIR -> short label
  case $1 in
    "$LOGS/commands") echo "pc$HOST_ID" ;;
    "$LOGS"/build/*) local b=${1##*/}; echo "build:${b%-commands}" ;;
    *) local n=${1#"$LOGS"/nodes/}; echo "${n%%/*}" ;;
  esac
}

show_commands() {   # [TOOL]
  local d f t
  mapfile -t dirs < <(journal_dirs)
  [ ${#dirs[@]} -gt 0 ] || { echo "no command journal yet (run something; VMs: logs collect)"; return; }
  if [ -z "$1" ]; then
    echo "command journal: calls per tool and source (logs collect pulls the VMs' journals)"
    local srcs=() d2
    for d in "${dirs[@]}"; do srcs+=("$(journal_src "$d")"); done
    printf '  %-20s' TOOL; for t in "${srcs[@]}"; do printf ' %9s' "${t:0:9}"; done; echo
    for t in $(for d in "${dirs[@]}"; do ls "$d"; done | grep -v '^all.log$' | sed 's/\.log$//' | sort -u); do
      printf '  %-20s' "$t"
      for d2 in "${dirs[@]}"; do
        f=$d2/$t.log
        if [ "$t" = files ]; then printf ' %9s' "$( [ -f "$f" ] && grep -c '> wrote ' "$f" || echo -)"
        else printf ' %9s' "$( [ -f "$f" ] && grep -c ' \$ ' "$f" || echo -)"; fi
      done
      echo
    done
    echo "  details: ./cluster.sh logs commands TOOL   (files = config files written; all.log per source = full order)"
  else
    t=$1
    for d in "${dirs[@]}"; do
      f=$d/$t.log; [ -f "$f" ] || continue
      sed "s|^|$(journal_src "$d")\t|" "$f"
    done | sort -s -t$'\t' -k2.1,2.19 | cut -f2- | grep . || echo "no '$t' calls journaled"
  fi
}

cmd_image() {   # add NAME FILE|URL [opts] | list
  case ${1:-list} in
    list) hub hubctl images ;;
    add)
      local name=${2:-} src=${3:-} size free up=/var/lib/lab/www/images/.${2:-x}.upload
      [ -n "$name" ] && [ -n "$src" ] || die "usage: $0 image add NAME FILE|URL [--type T] [--mem MB] [--disk SIZE] [--user LOGIN]"
      shift 3
      hub_reachable || die "hub not reachable"
      case $src in
        http://*|https://*)
          echo "the hub downloads $src"
          hub hubctl image add "$name" "$src" "$@" ;;
        *)
          [ -f "$src" ] || die "no file $src"
          qemu-img info "$src" 2>/dev/null | sed -n 's/^\(file format\|virtual size\): /  \1: /p'
          size=$(( $(stat -c %s "$src") / 1048576 ))
          free=$(hub "df -m /var/lib/lab | awk 'NR==2 {print \$4}'")
          [ "$free" -gt $((size * 2 + 200)) ] ||
            die "hub has ${free} MB free, needs ~$((size * 2 + 200)) MB for a ${size} MB image (bigger DISK_SIZE, rebuild the hub)"
          echo "uploading $src (${size} MB) to the hub"
          if command -v pv >/dev/null; then pv "$src"; else dd if="$src" bs=4M status=progress; fi |
            hub "cat > $up" || die "upload failed"
          hub hubctl image add "$name" --file "$up" "$@" ;;
      esac ;;
    *) die "usage: $0 image add NAME FILE|URL [...] | $0 images" ;;
  esac
}

check_remote_id() {
  [[ ${1:-} =~ ^[0-9]+$ ]] && [ "$1" -ge 2 ] && [ "$1" -le 254 ] || die "a remote PC's host ID is 2..254"
}
remote_add() {   # ID: key pair + peer on the main PC (again: keeps the keys)
  check_remote_id "$1"
  wg_need
  wg_keypair 1
  wg_keypair "$1"
  echo "PC $1: WireGuard peer $(cat "$WG_DIR/pc$1.pub") (tunnel $(wg_ip "$1"), underlay $(host_ip "$1"))"
  if ip link show "$UNDERLAY_BR" >/dev/null 2>&1; then wg_up; else echo "(the tunnel comes up with ./cluster.sh net-up or up)"; fi
}

cmd_host() {
  case ${1:-show} in
    init)
      shift
      local id="" nic="" wgep="" role ip
      while [ $# -gt 0 ]; do
        case $1 in
          --wg) [ -n "${2:-}" ] || die "usage: $0 host init ID --wg MAIN_PC_ADDRESS[:PORT]"; wgep=$2; shift 2 ;;
          -*) die "usage: $0 host init ID [UPLINK_NIC | --wg MAIN_PC_ADDRESS[:PORT]]" ;;
          *) if [ -z "$id" ]; then id=$1; elif [ -z "$nic" ]; then nic=$1; else die "usage: $0 host init ID [UPLINK_NIC | --wg ADDRESS]"; fi; shift ;;
        esac
      done
      [[ $id =~ ^[0-9]+$ ]] && [ "$id" -ge 1 ] && [ "$id" -le 254 ] || die "usage: $0 host init ID(1..254) [UPLINK_NIC | --wg MAIN_PC_ADDRESS]"
      if [ "$id" = 1 ]; then role=main; else role=worker; fi
      [ -z "$wgep" ] || [ "$role" = worker ] || die "--wg is for remote PCs (ID 2..254); the main PC is the other end"
      [ -z "$wgep" ] || [ -z "$nic" ] || die "a PC joins either through UPLINK_NIC or through --wg, not both"
      ip=$(host_ip "$id")
      if [ -n "$nic" ]; then ip link show "${nic%%.*}" >/dev/null 2>&1 || die "no interface ${nic%%.*}"; fi
      cat >host.conf <<EOF
# this PC in the vdc cluster (per PC, never copied to other PCs)
HOST_ID=$id
HOST_ROLE=$role
LABPC_IP=$ip
UPLINK_NIC=$nic
WG_ENDPOINT=$wgep
EOF
      echo "host.conf: host $id ($role), underlay $ip, uplink $(if [ -n "$wgep" ]; then echo "WireGuard to $wgep"; else echo "${nic:-none}"; fi)"
      echo "spokes here: $(HOST_ID=$id; spoke_name 1) $(HOST_ID=$id; spoke_ip 1), $(HOST_ID=$id; spoke_name 2) $(HOST_ID=$id; spoke_ip 2), ...  MACs $(HOST_ID=$id; spoke_mac 1) ..."
      if [ -n "$wgep" ] && { [ ! -s "$WG_DIR/pc$id.key" ] || [ ! -s "$WG_DIR/pc1.pub" ]; }; then
        echo "warning: this folder has no WireGuard key for PC $id: unpack the bundle made with 'host export FILE --remote $id' here"
      fi
      if [ "$role" = worker ]; then
        [ -n "$nic$wgep" ] || echo "warning: a worker without UPLINK_NIC or --wg cannot reach the hub (host init $id <NIC>)"
        echo "next: sudo ./cluster.sh net-up && sudo ./cluster.sh mtu-check && sudo ./cluster.sh spoke add"
      fi ;;
    show)
      echo "host $HOST_ID ($HOST_ROLE)  underlay $LABPC_IP  uplink $(uplink_text)"
      echo "spokes      $(spoke_name 1) .. $(spoke_name 99)   MACs $(spoke_mac 1) ..   hub $HUB_IP"
      if [ "$IP_MODE" = static ]; then echo "addresses   static: $(spoke_ip 1) .. $(spoke_ip 99)/$UNDERLAY_PREFIX"
      else echo "addresses   DHCP from the hub ($DHCP_START - $DHCP_END)"; fi
      if [ -n "$WG_ENDPOINT" ]; then
        local hs
        hs=$(wg show "$WG_IF" latest-handshakes 2>/dev/null | awk '{print $2; exit}' || true)
        echo "tunnel      $WG_IF $(wg_ip "$HOST_ID") -> main PC $WG_ENDPOINT, last handshake $(wg_ago "${hs:-0}")"
      fi
      [ -f host.conf ] || echo "(no host.conf: defaults of a single-PC main host)" ;;
    remote)
      [ "$HOST_ROLE" = main ] || die "remote PCs are added on the main PC"
      case ${2:-list} in
        add) remote_add "${3:-}"
             echo "next: sudo ./cluster.sh host export vdc-host-pc$3.tar --remote $3   (then copy it to PC $3)" ;;
        del)
          check_remote_id "${3:-}"
          [ -e "$WG_DIR/pc$3.pub" ] || die "PC $3 is not a remote PC here (host remote list)"
          rm -f "$WG_DIR/pc$3.key" "$WG_DIR/pc$3.pub"
          if ip link show "$UNDERLAY_BR" >/dev/null 2>&1; then wg_up; fi
          echo "PC $3 removed: its tunnel is closed and its key no longer works"
          echo "its spokes stay in the hub's list as NotReady until: ./cluster.sh hubctl node del <name>" ;;
        list) wg_list ;;
        *) die "usage: $0 host remote add ID | del ID | list" ;;
      esac ;;
    export)
      [ "$HOST_ROLE" = main ] || die "export from the main PC"
      shift
      local f="" rid="" extra=()
      while [ $# -gt 0 ]; do
        case $1 in
          --remote) check_remote_id "${2:-}"; rid=$2; shift 2 ;;
          -*) die "usage: $0 host export [FILE] [--remote ID]" ;;
          *) f=$1; shift ;;
        esac
      done
      f=${f:-vdc-host-bundle${rid:+-pc$rid}.tar}
      [ -f images/spoke.qcow2 ] || die "images/spoke.qcow2 missing (./cluster.sh build spoke)"
      [ -s "$ST/token" ] || die "run ./cluster.sh init first"
      if [ -n "$rid" ]; then
        remote_add "$rid"
        extra=(state/wg/pc1.pub "state/wg/pc$rid.key" "state/wg/pc$rid.pub")
      fi
      tar -cf "$f" --owner=0 --group=0 cluster.conf cluster.sh README*.md common hub spoke image \
        images/spoke.qcow2 state/token state/id_lab state/id_lab.pub "${extra[@]}"
      chmod 600 "$f"
      echo "bundle $f ($(du -h "$f" | cut -f1)) - contains the join token and lab SSH key${rid:+ and the WireGuard key of PC $rid}, keep it private"
      echo "on the other PC:  mkdir vdc-cluster && tar xf $(basename "$f") -C vdc-cluster && cd vdc-cluster"
      if [ -n "$rid" ]; then
        echo "                  sudo ./cluster.sh host init $rid --wg $(edge_addr || echo '<main PC campus address>')"
      else
        echo "                  sudo ./cluster.sh host init <ID> <UPLINK_NIC>"
      fi ;;
    *) die "usage: $0 host init ID [NIC | --wg ADDRESS] | show | export [FILE] [--remote ID] | remote add|del|list" ;;
  esac
}

# ---------------------------------------------------------------- edge (main PC)
# The main PC is the edge between the campus network and the lab: its campus address is the
# entry point, and these ports on it are forwarded into the lab (from EDGE_ALLOW only):
#   EDGE_HUB_SSH (45022)          -> hub:22           staff SSH to the hub
#   JUMP_PORT (45222)             -> hub:45222        tenant jump host
#   WEBCONSOLE_PORTS (45300-45399)-> hub, same port   ttyd web consoles
#   one of VM_SSH_PORTS per guest -> <guest>:22       given by the hub (hubctl ports)
#   tenant ports (TENANT_PORTS)   -> <target>:<port>  booked by tenants (hubctl port list)
# Floating IPs (FLOATING_POOL, hubctl fips) are 1:1 NAT: each attached one is added to the campus
# NIC, everything sent to it goes to its target, and the target's own traffic, which the hub
# sends back through this PC, leaves from it.
# It also routes the tenant subnets via the hub, so staff on this PC reach every guest.
# The rules live in chains of our own, VDC-EDGE and VDC-FIP / VDC-FIP-POST (nat) and
# VDC-EDGE-FWD (filter), rebuilt by 'edge sync' after every guest or network change.
EDGE_RT_PROTO=222          # our routes carry "proto 222" (ip route show proto 222)
: "${JUMP_PORT:=45222}" "${WEBCONSOLE_PORTS:=45300-45399}" "${EDGE_ALLOW:=0.0.0.0/0}"
EDGE_HUB_SSH=${EDGE_HUB_SSH-45022}
VM_SSH_PORTS=${VM_SSH_PORTS-46000-46999}
TENANT_PORTS=${TENANT_PORTS-47000-47999}
edge_if() {
  if [ -n "${EDGE_IF:-}" ]; then echo "$EDGE_IF"; return; fi
  ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}'
}
edge_addr() {
  local i; i=$(edge_if)
  [ -n "$i" ] && ip -4 -o addr show dev "$i" 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}'
}
edge_ipt() {   # TABLE CHAIN RULE...  (added once, on top)
  local t=$1 c=$2; shift 2
  iptables -t "$t" -C "$c" "$@" 2>/dev/null || iptables -t "$t" -I "$c" 1 "$@"
}
edge_clear() {
  local t r
  command -v iptables >/dev/null || return 0
  for t in nat filter; do
    iptables -t "$t" -S 2>/dev/null | { grep -- '--comment vdc-edge' || true; } | sed 's/^-A /-D /' |
      while read -r r; do eval "iptables -t $t $r" 2>/dev/null || true; done
  done
  for c in VDC-EDGE VDC-FIP VDC-FIP-POST; do
    iptables -t nat -F "$c" 2>/dev/null && iptables -t nat -X "$c" 2>/dev/null || true
  done
  iptables -t filter -F VDC-EDGE-FWD 2>/dev/null && iptables -t filter -X VDC-EDGE-FWD 2>/dev/null || true
  edge_fip_addrs ""
}
# the floating IPs this PC holds on its campus NIC, kept in state/edge.fips ("NIC ADDRESS")
edge_fip_addrs() {   # "ADDRESS ..." wanted on the campus NIC (empty: none); others are removed
  local want=" $1 " nic a i
  if [ -f "$ST/edge.fips" ]; then
    while read -r nic a; do
      [ -n "$a" ] || continue
      case $want in *" $a "*) [ "$nic" = "$(edge_if)" ] && continue ;; esac
      step "edge: floating IP $a off $nic"
      ip -4 addr del "$a/32" dev "$nic" 2>/dev/null || true
    done <"$ST/edge.fips"
  fi
  : >"$ST/edge.fips.tmp"
  i=$(edge_if || true)
  for a in $1; do
    [ -n "$i" ] || break
    if ! ip -4 -o addr show dev "$i" | grep -q " $a/32 "; then
      step "edge: floating IP $a on $i"
      ip -4 addr add "$a/32" dev "$i"
      # tell the campus switch and router where the address is now (best effort)
      if command -v arping >/dev/null; then (arping -q -U -c 2 -I "$i" "$a" >/dev/null 2>&1 &); fi
    fi
    echo "$i $a" >>"$ST/edge.fips.tmp"
  done
  mv "$ST/edge.fips.tmp" "$ST/edge.fips"
}
edge_forward_restore() {
  if [ -f "$ST/edge.ip_forward" ]; then
    sysctl -qw "net.ipv4.ip_forward=$(cat "$ST/edge.ip_forward")" 2>/dev/null || true
    rm -f "$ST/edge.ip_forward"
  fi
}
edge_on() { iptables -t nat -S PREROUTING 2>/dev/null | grep -q -- '-j VDC-EDGE'; }
edge_routes() {   # tenant subnets via the hub, from the hub's registry
  local sn tenants err
  [ "$HOST_ROLE" = main ] && ip link show "$UNDERLAY_BR" >/dev/null 2>&1 || return 0
  ip -4 -o addr show dev "$UNDERLAY_BR" | grep -q " $LABPC_IP/" ||
    { echo "warning: $UNDERLAY_BR does not have $LABPC_IP: ./cluster.sh net-up" >&2; return 0; }
  underlay_route 2>/dev/null || true
  if ! tenants=$(hub cat /var/lib/lab/tenants 2>&1); then
    echo "warning: no tenant routes, the hub did not answer: $tenants" >&2; return 0
  fi
  ip route flush proto "$EDGE_RT_PROTO" 2>/dev/null || true
  for sn in $(echo "$tenants" | awk 'NF >= 2 {print ($3 != "" ? $3 : "192.168." $2 ".0/24")}'); do
    # src: the hub lets only LABPC_IP into tenant subnets, whatever else br-under carries
    err=$(ip route replace "$sn" via "$HUB_IP" dev "$UNDERLAY_BR" src "$LABPC_IP" proto "$EDGE_RT_PROTO" 2>&1) ||
      echo "warning: route $sn via $HUB_IP: $err" >&2
  done
}
edge_guest_ports() {   # "PORT ADDRESS GUEST" per guest, from the hub
  [ -n "$VM_SSH_PORTS" ] || return 0
  hub hubctl ports 2>/dev/null | awk 'NR > 1 && $4 ~ /^[0-9]+$/ && $3 ~ /^[0-9.]+$/ {print $4, $3, $1}'
}
edge_tenant_ports() {   # "PORT PROTO ADDRESS TO TENANT" per tenant port, from the hub
  [ -n "$TENANT_PORTS" ] || return 0
  hub hubctl port list 2>/dev/null |
    awk 'NR > 1 && $1 ~ /^[0-9]+$/ && $5 ~ /^[0-9.]+$/ && $6 ~ /^[0-9]+$/ {print $1, $2, $5, $6, $3}'
}
edge_fips() {   # "FLOATING TENANT ADDRESS" per attached floating IP, from the hub
  hub hubctl fips 2>/dev/null | awk 'NR > 1 && $2 != "-" && $4 ~ /^[0-9.]+$/ {print $1, $2, $4}'
}
edge_rules() {   # CAMPUS_IF: (re)write our chains; the jumps into them are added by 'edge up'
  local i=$1 n=0 nt=0 nf=0 port addr guest proto to tenant fip fipl=
  iptables -t nat -N VDC-EDGE 2>/dev/null || iptables -t nat -F VDC-EDGE
  iptables -t filter -N VDC-EDGE-FWD 2>/dev/null || iptables -t filter -F VDC-EDGE-FWD
  # what was forwarded may pass, and its answers may come back (ctstate DNAT: both directions)
  iptables -t filter -A VDC-EDGE-FWD -i "$i" -o "$UNDERLAY_BR" -m conntrack --ctstate DNAT -j ACCEPT
  iptables -t filter -A VDC-EDGE-FWD -i "$UNDERLAY_BR" -o "$i" -m conntrack --ctstate DNAT -j ACCEPT
  if [ -n "$EDGE_HUB_SSH" ]; then
    iptables -t nat -A VDC-EDGE -p tcp --dport "$EDGE_HUB_SSH" -j DNAT --to-destination "$HUB_IP:22"
  fi
  iptables -t nat -A VDC-EDGE -p tcp --dport "$JUMP_PORT" -j DNAT --to-destination "$HUB_IP:$JUMP_PORT"
  if [ -n "$WEBCONSOLE_PORTS" ]; then   # no port in --to-destination: each keeps its own
    iptables -t nat -A VDC-EDGE -p tcp --dport "${WEBCONSOLE_PORTS/-/:}" -j DNAT --to-destination "$HUB_IP"
  fi
  while read -r port addr guest; do
    [ -n "$port" ] || continue
    iptables -t nat -A VDC-EDGE -p tcp --dport "$port" -m comment --comment "guest $guest" \
      -j DNAT --to-destination "$addr:22"
    n=$((n + 1))
  done < <(edge_guest_ports)
  while read -r port proto addr to tenant; do
    [ -n "$port" ] || continue
    iptables -t nat -A VDC-EDGE -p "$proto" --dport "$port" -m comment --comment "port $tenant" \
      -j DNAT --to-destination "$addr:$to"
    nt=$((nt + 1))
  done < <(edge_tenant_ports)
  # floating IPs: in through VDC-FIP (DNAT, no SNAT to this PC: the guest sees the real client);
  # out through VDC-FIP-POST (SNAT to the floating IP); forwarding both ways
  iptables -t nat -N VDC-FIP 2>/dev/null || iptables -t nat -F VDC-FIP
  iptables -t nat -N VDC-FIP-POST 2>/dev/null || iptables -t nat -F VDC-FIP-POST
  while read -r fip tenant addr; do
    [ -n "$fip" ] || continue
    iptables -t nat -A VDC-FIP -d "$fip" -m comment --comment "fip $tenant" -j DNAT --to-destination "$addr"
    iptables -t nat -A VDC-FIP-POST -o "$UNDERLAY_BR" -m conntrack --ctstate DNAT --ctorigdst "$fip" -j ACCEPT
    iptables -t nat -A VDC-FIP-POST -o "$i" -s "$addr" -j SNAT --to-source "$fip"
    iptables -t filter -A VDC-EDGE-FWD -i "$UNDERLAY_BR" -o "$i" -s "$addr" -j ACCEPT
    iptables -t filter -A VDC-EDGE-FWD -i "$i" -o "$UNDERLAY_BR" -d "$addr" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    fipl="$fipl $fip"
    nf=$((nf + 1))
  done < <(edge_fips)
  edge_fip_addrs "$fipl"
  echo "$n $nt $nf"
}

cmd_edge() {
  [ "$HOST_ROLE" = main ] || die "the edge is the main PC (it runs the hub)"
  local i a n
  case ${1:-status} in
    up|sync|routes)
      edge_routes
      i=$(edge_if || true)
      if [ -z "$i" ]; then
        echo "edge: no campus NIC (EDGE_IF is empty and there is no default route)"; return 0
      fi
      command -v iptables >/dev/null || die "the edge needs iptables"
      if [ "$1" != up ] && ! edge_on; then
        echo "edge: routes updated; the forwards are off (./cluster.sh edge up)"; return 0
      fi
      if [ "$1" = up ]; then
        step "edge: campus $i -> hub and guests, from $EDGE_ALLOW"
        edge_clear          # the campus address or EDGE_ALLOW may have changed
        want_set edge up
      fi
      # the one kernel setting the edge changes: remembered, and restored by 'edge down'
      [ -f "$ST/edge.ip_forward" ] || cat /proc/sys/net/ipv4/ip_forward >"$ST/edge.ip_forward"
      sysctl -qw net.ipv4.ip_forward=1
      a=$(edge_addr || true)   # before edge_rules: it adds the floating IPs to the same NIC
      n=$(edge_rules "$i")
      # only connections from EDGE_ALLOW to this PC's own address enter VDC-EDGE
      edge_ipt nat PREROUTING -i "$i" ${a:+-d "$a"} -s "$EDGE_ALLOW" -m comment --comment vdc-edge -j VDC-EDGE
      # and to the floating IPs: VDC-FIP
      edge_ipt nat PREROUTING -i "$i" -s "$EDGE_ALLOW" -m comment --comment vdc-edge -j VDC-FIP
      # from the lab's view the connection comes from this PC (LABPC_IP), so replies return here
      edge_ipt nat POSTROUTING -o "$UNDERLAY_BR" -m conntrack --ctstate DNAT -m comment --comment vdc-edge -j SNAT --to-source "$LABPC_IP"
      # ... except for floating IPs (VDC-FIP-POST first: it ACCEPTs those before that SNAT)
      iptables -t nat -D POSTROUTING -m comment --comment vdc-edge -j VDC-FIP-POST 2>/dev/null || true
      iptables -t nat -I POSTROUTING 1 -m comment --comment vdc-edge -j VDC-FIP-POST
      edge_ipt filter FORWARD -m comment --comment vdc-edge -j VDC-EDGE-FWD
      if [ "$1" = up ]; then
        set -- $n
        echo "edge up: ${a:-<this PC>} forwards hub SSH :${EDGE_HUB_SSH:--}, jump host :$JUMP_PORT," \
             "consoles :$WEBCONSOLE_PORTS, $1 guest SSH port(s), $2 tenant port(s), $3 floating IP(s); from $EDGE_ALLOW"
      fi ;;
    down)
      edge_clear
      ip route flush proto "$EDGE_RT_PROTO" 2>/dev/null || true
      edge_forward_restore
      want_set edge down
      echo "edge down: forwards and tenant routes removed" ;;
    status)
      i=$(edge_if || true); a=$(edge_addr || true)
      echo "campus NIC  ${i:-none}${a:+ ($a)}   allowed from $EDGE_ALLOW"
      if edge_on; then
        [ -z "$EDGE_HUB_SSH" ] || echo "hub ssh     ssh -p $EDGE_HUB_SSH root@${a:-<this PC>}"
        echo "jump host   ssh -J t-<tenant>@${a:-<this PC>}:$JUMP_PORT <user>@<guest>"
        echo "consoles    ${a:-<this PC>}:$WEBCONSOLE_PORTS -> $HUB_IP (hubctl consoles)"
        iptables -t nat -S VDC-EDGE 2>/dev/null | awk -v a="${a:-<this PC>}" '
          /--comment "?guest / {for (k = 1; k <= NF; k++) {if ($k == "--dport") p = $(k + 1); if ($k ~ /^"?guest$/) g = $(k + 1); if ($k == "--to-destination") d = $(k + 1)}
            gsub(/"/, "", g); printf "guest ssh   %-14s ssh -p %s <user>@%s   -> %s\n", g, p, a, d}
          /--comment "?port / {for (k = 1; k <= NF; k++) {if ($k == "--dport") p = $(k + 1); if ($k == "-p") pr = $(k + 1); if ($k ~ /^"?port$/) t = $(k + 1); if ($k == "--to-destination") d = $(k + 1)}
            gsub(/"/, "", t); printf "tenant port %-14s %s:%s/%s   -> %s\n", t, a, p, pr, d}'
        iptables -t nat -S VDC-FIP 2>/dev/null | awk '
          /--comment "?fip / {for (k = 1; k <= NF; k++) {if ($k == "-d") f = $(k + 1); if ($k ~ /^"?fip$/) t = $(k + 1); if ($k == "--to-destination") d = $(k + 1)}
            gsub(/"/, "", t); sub(/\/32$/, "", f); printf "floating ip %-14s %s   <-> %s\n", t, f, d}'
      else
        echo "forwards    off (./cluster.sh edge up)"
      fi
      echo "routes      $(ip route show proto "$EDGE_RT_PROTO" 2>/dev/null | awk '{print $1}' | tr '\n' ' ')" ;;
    *) die "usage: $0 edge up|down|status|sync" ;;
  esac
}

# ---------------------------------------------------------------- update running VMs
# Copies the lab scripts and cluster.conf into the running hub and spokes and restarts
# their services, so changes reach a cluster without rebuilding it (and losing the hub's
# tenants). New packages are added where needed (ttyd on the hub).
UPDATE_HUB='set -e; K=/tmp/kit-update
cp -a $K/common/rootfs/. /; cp -a $K/hub/rootfs/. /
chmod 755 /usr/local/sbin/* /etc/init.d/lab-* /usr/local/lib/lab/cgi.sh /var/lib/lab/www/cgi-bin/*
chmod 755 /etc/lab/scheduler.d/* 2>/dev/null || true
install -m 600 $K/cluster.conf /etc/lab/cluster.env
/usr/local/lib/lab/lab-trace --install /usr/local/lib/lab/trace.d >/dev/null 2>&1 || true
export LAB_TRACE_CTX="cluster.sh update"
/usr/local/sbin/lab-hub-config --running
rc-service lab-api restart >/dev/null
rm -rf $K'
UPDATE_SPOKE='set -e; K=/tmp/kit-update
cp -a $K/common/rootfs/. /; cp -a $K/spoke/rootfs/. /
chmod 755 /usr/local/sbin/* /etc/init.d/lab-*
install -m 600 $K/cluster.conf /etc/lab/cluster.env
/usr/local/lib/lab/lab-trace --install /usr/local/lib/lab/trace.d >/dev/null 2>&1 || true
rc-service lab-agent restart >/dev/null
rm -rf $K'

update_node() {   # NAME IP SCRIPT TARBALL
  if lab_ssh "$2" "rm -rf /tmp/kit-update && mkdir -p /tmp/kit-update && tar -xzf - -C /tmp/kit-update && sh -c '$3'" <"$4" \
      >>"$LOGS/update.log" 2>&1; then
    echo "  $1  updated"
  else
    echo "  $1  FAILED (logs/update.log)"; return 1
  fi
}

cmd_update() {
  [ "$HOST_ROLE" = main ] || die "update runs on the main PC (it reaches the hub and every spoke)"
  local what=${1:-all} tarf n ip fails=0
  case $what in all|hub|spokes) ;; *) die "usage: $0 update [all|hub|spokes]" ;; esac
  hub_reachable || die "the hub does not answer SSH ($0 list)"
  tarf=$(mktemp)
  tar -C "$KIT" -czf "$tarf" cluster.conf common/rootfs hub/rootfs spoke/rootfs
  echo "== update: lab scripts and cluster.conf into the running VMs (log: logs/update.log)"
  if [ "$what" != spokes ]; then
    step "update hub"
    update_node hub "$HUB_IP" "$UPDATE_HUB" "$tarf" || fails=1
  fi
  if [ "$what" != hub ]; then
    while read -r n ip _; do
      [ -n "$n" ] || continue
      step "update spoke $n"
      update_node "$n" "$ip" "$UPDATE_SPOKE" "$tarf" || fails=1
    done < <(hub cat /var/lib/lab/nodes)
  fi
  rm -f "$tarf"
  if [ "${EDGE:-yes}" = yes ]; then cmd_edge up; fi
  if [ -x "$CVENV/bin/python" ] && cloud_pid api >/dev/null; then echo "== cloud API"; cmd_cloud restart; fi
  [ "$fails" = 0 ] || die "some nodes were not updated"
  echo "done. Existing guests keep their old network settings until recreated (see README: Access to guests)"
}

# ---------------------------------------------------------------- placement plug-ins
# The hub decides where a guest goes (hubctl vm add, so also the API). With SCHED_MODE shadow or
# active it asks a plug-in from hub/rootfs/etc/lab/scheduler.d (on the hub: /etc/lab/scheduler.d).
# scheduler/ holds the templates, the checker and the simulator (README-scheduler.md).
SCHED_KIT_DIR=$KIT/hub/rootfs/etc/lab/scheduler.d

cmd_sched() {
  local f name
  case ${1:-list} in
    list|log|input|check) hub_reachable || die "the hub does not answer SSH ($0 list)"; hub hubctl sched "$@" ;;
    install)
      f=${2:-}; [ -f "$f" ] || die "usage: $0 sched install FILE [POLICY]"
      name=${3:-$(basename "$f")}; name=${name%.*}
      [[ $name =~ ^[a-z][a-z0-9_-]{0,23}$ ]] || die "policy name: a-z, 0-9, '-', '_' (from the file name, or give it)"
      [ "$name" != builtin ] || die "'builtin' is the name of the built-in rule"
      echo "== check $f against scheduler/examples"
      chmod +x "$f"
      "$KIT/scheduler/test-plugin.sh" "$(readlink -f "$f")" || die "fix the plug-in first (README-scheduler.md: Rules)"
      local ext=""; case $(basename "$f") in *.*) ext=.${f##*.} ;; esac
      rm -f "$SCHED_KIT_DIR/$name" "$SCHED_KIT_DIR/$name".*
      install -m 755 "$f" "$SCHED_KIT_DIR/$name$ext"
      echo "kept in the kit: hub/rootfs/etc/lab/scheduler.d/$name$ext (a rebuilt hub has it too)"
      if hub_reachable; then
        step "install placement plug-in $name on the hub"
        hub "rm -f /etc/lab/scheduler.d/$name /etc/lab/scheduler.d/$name.*; mkdir -p /etc/lab/scheduler.d;
             cat >/etc/lab/scheduler.d/$name$ext && chmod 755 /etc/lab/scheduler.d/$name$ext" <"$f"
        echo "== check on the hub, with the live state"
        hub hubctl sched check "$name" || die "it does not work on the hub (an interpreter missing? python3: apk add python3 on the hub)"
        echo "use it: SCHED_DEFAULT=$name or 'hubctl tenant set T policy $name' or 'vm add ... --policy $name'"
      else
        echo "the hub does not answer: it gets the plug-in with ./cluster.sh update hub"
      fi ;;
    remove)
      name=${2:-}; [[ $name =~ ^[a-z][a-z0-9_-]{0,23}$ ]] || die "usage: $0 sched remove POLICY"
      [ "$name" != "${SCHED_DEFAULT:-spread}" ] || die "$name is SCHED_DEFAULT in cluster.conf: choose another default first"
      rm -f "$SCHED_KIT_DIR/$name" "$SCHED_KIT_DIR/$name".*
      if hub_reachable; then
        hub "rm -f /etc/lab/scheduler.d/$name /etc/lab/scheduler.d/$name.*"
        if hub "grep -q ' $name\$' /var/lib/lab/policies 2>/dev/null"; then
          echo "warning: tenants still use $name (hubctl sched list); their guests are placed by the built-in rule until changed"
        fi
      fi
      echo "placement plug-in $name removed" ;;
    mode)
      case ${2:-} in off|shadow|active) ;; *) die "usage: $0 sched mode off|shadow|active" ;; esac
      if grep -q '^SCHED_MODE=' "$KIT/cluster.conf"; then
        sed -i "s/^SCHED_MODE=[a-z]*/SCHED_MODE=$2/" "$KIT/cluster.conf"
      else echo "SCHED_MODE=$2" >>"$KIT/cluster.conf"; fi
      if hub_reachable; then
        step "cluster.conf to the hub (SCHED_MODE=$2)"
        hub "cat >/etc/lab/cluster.env && chmod 600 /etc/lab/cluster.env" <"$KIT/cluster.conf"
        echo "placement mode $2 (cluster.conf and the hub)"
      else
        echo "placement mode $2 in cluster.conf; the hub gets it with ./cluster.sh update hub"
      fi ;;
    *) die "usage: $0 sched list | log [-n N] | input OPTIONS | check POLICY | install FILE [POLICY] | remove POLICY | mode off|shadow|active" ;;
  esac
}

# ---------------------------------------------------------------- start after a reboot
# 'boot' brings this PC's part of the lab back after a reboot, as it was before: the underlay
# (and WireGuard), then on the main PC the hub (followed until Ready), the spokes, the edge and
# the cloud API. A VM stopped on purpose ('stop NAME') stays off; so do the edge after
# 'edge down' and the cloud API after 'cloud stop' (CLOUD_AUTOSTART=last). 'shutdown' powers
# everything off cleanly and leaves those choices as they are. 'autostart on' runs both from a
# systemd unit at power on and off; without systemd, call them from the PC's own start scripts.
AUTOSTART_UNIT=/etc/systemd/system/vdc-cluster.service
: "${CLOUD_AUTOSTART:=last}"

boot_vm() {   # NAME: start one VM; a failure is reported, not fatal (the others still start)
  if running "$1"; then echo "  $1  already running"; return 1; fi
  mark_offset "$1"
  if (vm_start "$1"); then return 0; fi
  echo "  $1  did not start (logs/vm/$1.qemu.log)"; return 1
}

cloud_boot() {
  [ -x "$CVENV/bin/uvicorn" ] || return 0           # not installed on this PC
  case $CLOUD_AUTOSTART in
    no)   echo "cloud API: not started (CLOUD_AUTOSTART=no)"; return 0 ;;
    last) if [ "$(want_get cloud)" != up ]; then
            echo "cloud API: it was stopped before the reboot, so it stays off (./cluster.sh cloud start)"; return 0
          fi ;;
    yes)  ;;
    *)    echo "warning: CLOUD_AUTOSTART must be last, yes or no (it is '$CLOUD_AUTOSTART'): cloud API not started"; return 0 ;;
  esac
  echo
  (cmd_cloud start) || echo "warning: the cloud API did not start (./cluster.sh cloud logs api)"
}

cmd_boot() {
  local n started=()
  echo "== boot: host $HOST_ID ($HOST_ROLE), uplink $(uplink_text)"
  cmd_net_up
  if [ "$HOST_ROLE" = main ] && [ -f "$VMS/hub.env" ]; then
    echo "== hub"
    if ! vm_wanted hub; then echo "  hub  stopped on purpose: stays off (./cluster.sh start hub)"
    elif boot_vm hub; then watch_boot hub || true; fi
  fi
  [ -z "$(vm_names | grep -vx hub || true)" ] || echo "== spokes"
  for n in $(vm_names | grep -vx hub || true); do
    if ! vm_wanted "$n"; then echo "  $n  stopped on purpose: stays off (./cluster.sh start $n)"; continue; fi
    if boot_vm "$n"; then started+=("$n"); fi
  done
  if [ ${#started[@]} -gt 0 ]; then
    if hub_reachable; then watch_boot "${started[@]}" || true
    else echo "the hub ($HUB_IP) does not answer yet: the spokes join by themselves once it does"; fi
  fi
  if [ "$HOST_ROLE" = main ] && running hub; then
    echo
    if [ "${EDGE:-yes}" = yes ] && [ "$(want_get edge)" != down ]; then (cmd_edge up) || echo "warning: edge up failed"
    else edge_routes || true; echo "edge: forwards stay off"; fi
    cloud_boot
  fi
  echo; echo "boot done"
  return 0   # never fail: systemd would stop the unit and with it the VMs that did start
}

cmd_shutdown() {
  local n pids=()
  KEEP_WANT=1
  echo "== shutdown: host $HOST_ID (what runs now starts again with ./cluster.sh boot)"
  if [ "$HOST_ROLE" = main ] && [ -x "$CVENV/bin/python" ]; then cmd_cloud stop; fi
  # spokes together (each gets up to 60 s to power off), the hub last
  for n in $(vm_names | grep -vx hub || true); do
    if running "$n"; then vm_stop "$n" & pids+=($!); fi
  done
  # only these: a bare 'wait' would also wait for the log writer of start_log
  if [ ${#pids[@]} -gt 0 ]; then wait "${pids[@]}" || true; fi
  if running hub; then vm_stop hub; fi
  echo "shutdown done"
}

autostart_unit() {
  cat <<UNIT
[Unit]
Description=vdc-cluster: lab VMs of $KIT
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$KIT/cluster.sh boot
ExecStop=$KIT/cluster.sh shutdown
TimeoutStartSec=30min
TimeoutStopSec=10min

[Install]
WantedBy=multi-user.target
UNIT
}

cmd_autostart() {
  local n
  case ${1:-status} in
    on)
      if ! command -v systemctl >/dev/null || [ ! -d /run/systemd/system ]; then
        echo "this PC does not run systemd. Call these from its own start and stop scripts instead:"
        echo "  at power on:   $KIT/cluster.sh boot       (e.g. root's crontab: @reboot $KIT/cluster.sh boot)"
        echo "  at power off:  $KIT/cluster.sh shutdown"
        return 1
      fi
      if [ -f "$AUTOSTART_UNIT" ] && ! grep -qx "ExecStart=$KIT/cluster.sh boot" "$AUTOSTART_UNIT"; then
        die "$AUTOSTART_UNIT starts another copy of the kit ($(sed -n 's/^ExecStart=//p' "$AUTOSTART_UNIT")): autostart off there first"
      fi
      step "systemd unit: boot at power on, shutdown at power off"
      autostart_unit >"$AUTOSTART_UNIT"
      systemctl daemon-reload
      systemctl enable vdc-cluster.service >/dev/null 2>&1
      # active from now on, so this power off already runs 'shutdown' (boot only starts what is not running)
      if ! systemctl is-active --quiet vdc-cluster.service; then
        echo "starting the unit now (it runs ./cluster.sh boot: what already runs is left alone) ..."
        systemctl start --no-block vdc-cluster.service
      fi
      echo "autostart on: $AUTOSTART_UNIT (log: logs/cluster.log, journalctl -u vdc-cluster)" ;;
    off)
      if [ -f "$AUTOSTART_UNIT" ]; then
        systemctl disable vdc-cluster.service >/dev/null 2>&1 || true
        rm -f "$AUTOSTART_UNIT"
        systemctl daemon-reload 2>/dev/null || true
      fi
      echo "autostart off: nothing starts at the next boot (the lab keeps running now; ./cluster.sh boot starts it by hand)" ;;
    status)
      if [ -f "$AUTOSTART_UNIT" ] && systemctl is-enabled --quiet vdc-cluster.service 2>/dev/null; then
        echo "autostart  on ($AUTOSTART_UNIT, $(systemctl is-active vdc-cluster.service 2>/dev/null))"
      else echo "autostart  off (./cluster.sh autostart on)"; fi
      echo "at boot this PC starts:"
      echo "  underlay   $UNDERLAY_BR, uplink $(uplink_text)"
      for n in $( (vm_names | grep -x hub; vm_names | grep -vx hub) || true); do
        printf '  %-10s %s\n' "$n" "$(vm_wanted "$n" && echo start || echo 'stays off (stopped on purpose)')"
      done
      if [ "$HOST_ROLE" = main ]; then
        printf '  %-10s %s\n' edge "$( [ "${EDGE:-yes}" = yes ] && [ "$(want_get edge)" != down ] && echo up || echo off)"
        if [ -x "$CVENV/bin/uvicorn" ]; then
          case $CLOUD_AUTOSTART in
            yes) n=start ;;
            no) n="stays off (CLOUD_AUTOSTART=no)" ;;
            *) if [ "$(want_get cloud)" = up ]; then n="start (it was running)"; else n="stays off (it was stopped)"; fi ;;
          esac
          printf '  %-10s %s\n' "cloud API" "$n"
        fi
      fi ;;
    *) die "usage: $0 autostart on|off|status" ;;
  esac
}

# ---------------------------------------------------------------- cloud API (cloud/)
# The FastAPI service in cloud/ (NIST CCRA: /tenant /provider /audit /carrier) runs on the main
# PC next to the kit. Code in cloud/; everything it creates in state/cloud/ and logs/cloud/:
# its own Python environment and pip cache, database, secrets, a private Redis (job queue, on a
# Unix socket, no TCP port) and cloudflared (tunnels). It installs no system packages and uses
# no system services.
CLOUD=$KIT/cloud
CST=$ST/cloud
CVENV=$CST/venv
: "${CLOUD_PORT:=36100}" "${CLOUD_BIND:=0.0.0.0}" "${CLOUD_ADMIN_USER:=admin}"
: "${CLOUD_VNI_MIN:=100}" "${CLOUD_VNI_MAX:=254}"
: "${CLOUD_SUBNET_TEMPLATE:=10.{vni}.20.0/24}" "${CLOUD_METER_MINUTES:=5}"
: "${CLOUD_QUEUE:=redis}" "${CLOUD_TUNNELS:=yes}" "${CLOUD_TUNNEL_HOURS:=8}" "${CLOUD_TUNNELS_PER_TENANT:=2}"
: "${CLOUD_TUNNEL_PROTOCOL:=auto}"
if [ "$CLOUD_QUEUE" = redis ]; then CLOUD_PROCS="redis api worker meter"; else CLOUD_PROCS="api worker meter"; fi
CLOUD_REDIS_SOCK=$CST/redis.sock
CLOUD_REDIS_URL="unix://$CLOUD_REDIS_SOCK?db=0"
# Python stays inside the folder: no user site-packages, pip cache and bytecode in state/cloud/
export PYTHONNOUSERSITE=1 PIP_CACHE_DIR=$CST/pip-cache PYTHONPYCACHEPREFIX=$CST/pycache PIP_DISABLE_PIP_VERSION_CHECK=1

cloud_env_file() {   # state/cloud/cloud.env: the processes' settings (also the systemd EnvironmentFile)
  ( umask 077
    cat >"$CST/cloud.env" <<ENV
VDC_KIT=$KIT
VDC_HUB=$HUB_IP
VDC_DB=sqlite:///$CST/cloud.db
PYTHONNOUSERSITE=1
PYTHONPYCACHEPREFIX=$CST/pycache
VDC_JWT_SECRET=$(cat "$CST/jwt-secret")
VDC_ADMIN_USER=$CLOUD_ADMIN_USER
VDC_ADMIN_PASSWORD=$(cat "$CST/admin-password")
VDC_VNI_MIN=$CLOUD_VNI_MIN
VDC_VNI_MAX=$CLOUD_VNI_MAX
VDC_SUBNET_TEMPLATE=$CLOUD_SUBNET_TEMPLATE
VDC_METER_MINUTES=$CLOUD_METER_MINUTES
VDC_SUDO=
VDC_EDGE_HOST=$(edge_addr || true)
VDC_JUMP_PORT=$JUMP_PORT
VDC_EDGE=${EDGE:-yes}
VDC_WEBCONSOLE_PORTS=$WEBCONSOLE_PORTS
VDC_WEBCONSOLE_MINUTES=${WEBCONSOLE_MINUTES:-60}
VDC_GUEST_PASSWORD=${GUEST_PASSWORD:-vdclab}
VDC_QUEUE_BACKEND=$CLOUD_QUEUE
REDIS_URL=$CLOUD_REDIS_URL
VDC_API_PORT=$CLOUD_PORT
VDC_TUNNELS=$CLOUD_TUNNELS
VDC_CLOUDFLARED=$(cloudflared_bin || true)
VDC_TUNNEL_DIR=$CST/tunnels
VDC_TUNNEL_HOURS=$CLOUD_TUNNEL_HOURS
VDC_TUNNELS_PER_TENANT=$CLOUD_TUNNELS_PER_TENANT
VDC_TUNNEL_PROTOCOL=$CLOUD_TUNNEL_PROTOCOL
ENV
  )
}

# ---- the private Redis: a binary on PATH or one built into state/cloud/redis; its own config,
#      data and socket in state/cloud/ (not the system's Redis service)
redis_bin() {
  if [ -x "$CST/redis/bin/redis-server" ]; then echo "$CST/redis/bin/redis-server"; return; fi
  command -v redis-server
}
redis_conf() {
  cat >"$CST/redis.conf" <<RCONF
# private Redis of the vdc-cluster cloud API (job queue) - written by cluster.sh
port 0
unixsocket $CLOUD_REDIS_SOCK
unixsocketperm 700
dir $CST
dbfilename redis.rdb
save 60 1
appendonly no
daemonize no
logfile ""
protected-mode yes
RCONF
}
redis_build() {   # from source, into state/cloud/redis (needs make and a C compiler)
  local src=$CST/redis-src
  command -v make >/dev/null && command -v cc >/dev/null ||
    die "no redis-server on this PC and no make/cc to build one: put a redis-server binary on PATH, or set CLOUD_QUEUE=sqlite"
  echo "  building Redis from source into state/cloud/redis (once, about a minute)"
  rm -rf "$src"; mkdir -p "$src" "$CST/redis/bin"
  "$CVENV/bin/python" -c "import urllib.request, sys; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])" \
      https://download.redis.io/redis-stable.tar.gz "$src/redis.tgz" ||
    "$CVENV/bin/python" -c "import urllib.request, sys; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])" \
      https://github.com/redis/redis/archive/refs/tags/7.2.6.tar.gz "$src/redis.tgz" ||
    die "cannot download Redis (no internet?)"
  tar -xzf "$src/redis.tgz" -C "$src" --strip-components=1
  make -C "$src/src" -j"$(nproc)" BUILD_TLS=no MALLOC=libc redis-server >"$LOGS/cloud/redis-build.log" 2>&1 ||
    die "the Redis build failed (logs/cloud/redis-build.log)"
  cp "$src/src/redis-server" "$CST/redis/bin/"
  rm -rf "$src"
}
redis_up() { "$CVENV/bin/python" -c "import redis, sys; redis.from_url(sys.argv[1]).ping()" "$CLOUD_REDIS_URL" 2>/dev/null; }

# ---- cloudflared, for Cloudflare quick tunnels (https://<random>.trycloudflare.com, no account)
cloudflared_bin() {
  if [ -x "$CST/bin/cloudflared" ]; then echo "$CST/bin/cloudflared"; return; fi
  command -v cloudflared
}
cloudflared_get() {
  local arch b=$CST/bin/cloudflared
  [ "$CLOUD_TUNNELS" = yes ] || return 0
  [ -x "$b" ] && return 0
  case $(uname -m) in
    x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; armv7l) arch=arm ;;
    *) echo "  note: no cloudflared build for $(uname -m): tunnels will not work"; return 0 ;;
  esac
  echo "  cloudflared into state/cloud/bin (Cloudflare quick tunnels)"
  mkdir -p "$CST/bin"
  if "$CVENV/bin/python" -c "import urllib.request, sys; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])" \
       "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$arch" "$b.part" &&
     chmod 755 "$b.part" && "$b.part" --version >/dev/null 2>&1; then
    mv "$b.part" "$b"
  else
    rm -f "$b.part"
    echo "  warning: cloudflared download failed: tunnels will not work until 'cloud install' succeeds"
  fi
}
tunnels_stop() {   # the tunnel processes the API started (it marks them closed on its next start)
  local f
  for f in "$CST"/tunnels/*.pid; do
    [ -f "$f" ] || continue
    kill -TERM -- "-$(cat "$f")" 2>/dev/null || kill "$(cat "$f")" 2>/dev/null || true
    rm -f "$f"
  done
}

cloud_cmd() {   # PROC -> the command line of one process
  case $1 in
    redis)  echo "$(redis_bin) $CST/redis.conf" ;;
    api)    echo "$CVENV/bin/uvicorn app.main:app --host $CLOUD_BIND --port $CLOUD_PORT" ;;
    worker) echo "$CVENV/bin/python -m app.worker" ;;
    meter)  echo "$CVENV/bin/python -m app.metering" ;;
  esac
}

cloud_pid() { local p=$CST/$1.pid; [ -f "$p" ] && kill -0 "$(cat "$p")" 2>/dev/null && cat "$p"; }
cloud_systemd() { systemctl is-active --quiet "vdc-cloud-$1" 2>/dev/null; }
cloud_venv() {   # a private Python environment in state/cloud/venv (no system packages)
  [ -x "$CVENV/bin/python" ] && [ -x "$CVENV/bin/pip" ] && return 0
  command -v python3 >/dev/null || die "python3 is needed (3.10 or newer)"
  python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' || die "python3 is too old: 3.10 or newer is needed"
  rm -rf "$CVENV"
  if python3 -m venv "$CVENV" 2>/dev/null; then return 0; fi
  # Debian/Ubuntu without python3-venv: a venv without pip, then pip from PyPI into it
  echo "  (python3 has no ensurepip: bootstrapping pip inside state/cloud/venv)"
  rm -rf "$CVENV"
  python3 -m venv --without-pip "$CVENV" || die "python3 -m venv does not work here"
  "$CVENV/bin/python" -c "import urllib.request; urllib.request.urlretrieve('https://bootstrap.pypa.io/get-pip.py', '$CST/get-pip.py')" ||
    die "cannot download get-pip.py (no internet?)"
  "$CVENV/bin/python" "$CST/get-pip.py" -q || die "pip bootstrap failed"
  rm -f "$CST/get-pip.py"
}

cloud_unit() {   # PROC -> systemd unit text
  cat <<UNIT
[Unit]
Description=vdc-cloud $1 ($KIT)
After=network-online.target$([ "$1" = redis ] || [ "$CLOUD_QUEUE" != redis ] || echo " vdc-cloud-redis.service")

[Service]
EnvironmentFile=$CST/cloud.env
WorkingDirectory=$CLOUD
ExecStart=$(cloud_cmd "$1")
StandardOutput=append:$LOGS/cloud/$1.log
StandardError=append:$LOGS/cloud/$1.log
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
}

cmd_cloud() {
  [ "$HOST_ROLE" = main ] || die "the cloud API runs on the main PC (it drives the hub)"
  mkdir -p "$CST" "$LOGS/cloud"; chmod 700 "$CST"
  local p pid i
  case ${1:-status} in
    install)
      echo "== cloud install: Python environment, Redis, cloudflared, database and secrets, all in state/cloud/"
      cloud_venv
      echo "  pip install -r cloud/requirements.txt"
      "$CVENV/bin/pip" install -q --upgrade pip
      "$CVENV/bin/pip" install -q -r "$CLOUD/requirements.txt"
      if [ "${2:-}" = --dev ]; then "$CVENV/bin/pip" install -q -r "$CLOUD/requirements-dev.txt"; fi
      if [ "$CLOUD_QUEUE" = redis ]; then
        if redis_bin >/dev/null; then echo "  redis-server: $(redis_bin)"; else redis_build; fi
      fi
      cloudflared_get
      [ -s "$CST/jwt-secret" ] || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$CST/jwt-secret"
      [ -s "$CST/admin-password" ] || head -c 12 /dev/urandom | base64 | tr -d '/+=' | cut -c1-14 >"$CST/admin-password"
      chmod 600 "$CST/jwt-secret" "$CST/admin-password"
      cloud_env_file
      echo "installed. provider login: $CLOUD_ADMIN_USER / $(cat "$CST/admin-password")  (state/cloud/admin-password)"
      echo "next: ./cluster.sh cloud start" ;;
    start)
      [ -x "$CVENV/bin/uvicorn" ] || die "not installed: ./cluster.sh cloud install"
      cloud_env_file
      echo "== cloud start"
      if [ "$CLOUD_QUEUE" = redis ]; then
        redis_bin >/dev/null || die "no redis-server: ./cluster.sh cloud install (or CLOUD_QUEUE=sqlite)"
        redis_conf
      fi
      for p in $CLOUD_PROCS; do
        if cloud_systemd "$p"; then echo "  $p  runs under systemd (vdc-cloud-$p)"; continue; fi
        if pid=$(cloud_pid "$p"); then echo "  $p  already running (pid $pid)"; continue; fi
        # shellcheck disable=SC2046
        (cd "$CLOUD" && set -a && . "$CST/cloud.env" && set +a &&
          exec setsid $(cloud_cmd "$p") >>"$LOGS/cloud/$p.log" 2>&1 </dev/null) &
        echo $! >"$CST/$p.pid"
        echo "  $p  started (pid $!, log logs/cloud/$p.log)"
        if [ "$p" = redis ]; then
          for i in $(seq 20); do redis_up && break; sleep 0.5; done
          redis_up || die "the private Redis did not start (logs/cloud/redis.log)"
        fi
      done
      for i in $(seq 20); do
        "$CVENV/bin/python" -c "import urllib.request,sys; urllib.request.urlopen(sys.argv[1], timeout=2)" \
          "http://127.0.0.1:$CLOUD_PORT/" 2>/dev/null && break
        sleep 1
      done
      [ "$i" -lt 20 ] || die "the API does not answer on port $CLOUD_PORT: tail logs/cloud/api.log"
      want_set cloud up
      echo "cloud API up: http://$LABPC_IP:$CLOUD_PORT/docs   (provider: $CLOUD_ADMIN_USER / $(cat "$CST/admin-password"))" ;;
    stop)
      tunnels_stop
      for p in $(echo "$CLOUD_PROCS" | tr ' ' '\n' | tac); do    # Redis last
        if pid=$(cloud_pid "$p"); then kill "$pid" 2>/dev/null || true; echo "  $p  stopped"; fi
        rm -f "$CST/$p.pid"
      done
      want_set cloud down ;;
    restart) cmd_cloud stop; cmd_cloud start ;;
    status)
      [ -x "$CVENV/bin/python" ] || { echo "cloud API: not installed (./cluster.sh cloud install)"; return 0; }
      for p in $CLOUD_PROCS; do
        if cloud_systemd "$p"; then echo "  $p  running (systemd vdc-cloud-$p)"
        elif pid=$(cloud_pid "$p"); then echo "  $p  running (pid $pid)"
        else echo "  $p  stopped"; fi
      done
      if [ "$CLOUD_QUEUE" = redis ]; then
        if redis_up; then echo "  queue   Redis on state/cloud/redis.sock"; else echo "  queue   Redis not reachable"; fi
      else echo "  queue   SQLite (CLOUD_QUEUE=sqlite)"; fi
      echo "  tunnels $(ls "$CST"/tunnels/*.pid 2>/dev/null | wc -l) running, cloudflared: $(cloudflared_bin || echo missing)"
      echo "  url     http://$LABPC_IP:$CLOUD_PORT/docs" ;;
    logs)
      p=${2:-api}
      case " $CLOUD_PROCS " in *" $p "*) ;; *) die "usage: $0 cloud logs [$(echo "$CLOUD_PROCS" | tr ' ' '|')]" ;; esac
      exec tail -n 40 -F "$LOGS/cloud/$p.log" ;;
    admin) echo "provider login: $CLOUD_ADMIN_USER / $(cat "$CST/admin-password" 2>/dev/null || echo '(not installed)')" ;;
    enable)   # the processes under systemd: they survive reboots (the one step outside
              # the folder: unit files in /etc/systemd/system, removed again by 'cloud disable')
      [ -x "$CVENV/bin/uvicorn" ] || die "not installed: ./cluster.sh cloud install"
      command -v systemctl >/dev/null || die "no systemd on this PC: use ./cluster.sh cloud start"
      cloud_env_file
      cmd_cloud stop >/dev/null
      for p in $CLOUD_PROCS; do cloud_unit "$p" >"/etc/systemd/system/vdc-cloud-$p.service"; done
      systemctl daemon-reload
      for p in $CLOUD_PROCS; do systemctl enable --now "vdc-cloud-$p" >/dev/null 2>&1; done
      want_set cloud up
      echo "systemd: $(for p in $CLOUD_PROCS; do printf 'vdc-cloud-%s ' "$p"; done)enabled and started"
      echo "  note: these start the API at every boot; ./cluster.sh autostart on brings back the VMs too" ;;
    disable)
      for p in $CLOUD_PROCS; do
        systemctl disable --now "vdc-cloud-$p" 2>/dev/null || true
        rm -f "/etc/systemd/system/vdc-cloud-$p.service"
      done
      systemctl daemon-reload 2>/dev/null || true
      want_set cloud down
      echo "systemd units removed (start by hand: ./cluster.sh cloud start)" ;;
    test)
      [ -x "$CVENV/bin/python" ] || die "not installed: ./cluster.sh cloud install --dev"
      [ -x "$CVENV/bin/pytest" ] || "$CVENV/bin/pip" install -q -r "$CLOUD/requirements-dev.txt"
      (cd "$CLOUD" && "$CVENV/bin/pytest" -q -p no:cacheprovider tests) ;;
    *) die "usage: $0 cloud install [--dev]|start|stop|restart|status|logs [PROC]|admin|enable|disable|test" ;;
  esac
}

ARGS=("$@")
check_host
case ${1:-help} in
  console|ssh|hubctl|capture|help|-h|--help) ;;
  logs) if [ "${2:-}" != tail ] && [ "${2:-}" != commands ]; then need_root; start_log "$*"; fi ;;
  cloud) need_root; case ${2:-status} in logs|status|admin) ;; *) start_log "$*" ;; esac ;;
  *) need_root; start_log "$*"; trace_setup "$@" ;;
esac
case ${1:-help} in
  init) need_root; cmd_init ;;
  build) shift; image/build.sh "${1:-all}" ;;
  net-up) cmd_net_up ;;
  net-down) cmd_net_down ;;
  mtu-check) cmd_mtu_check "${2:-}" ;;
  cloud) shift; cmd_cloud "$@" ;;
  edge) shift; cmd_edge "$@" ;;
  update) shift; cmd_update "$@" ;;
  up) cmd_up ;;
  boot) cmd_boot ;;
  sched) shift; cmd_sched "$@" ;;
  shutdown) cmd_shutdown ;;
  autostart) shift; cmd_autostart "$@" ;;
  spoke) [ "${2:-}" = add ] || die "usage: $0 spoke add [COUNT]"; cmd_spoke_add "${3:-1}" ;;
  start) [ -n "${2:-}" ] || die "usage: $0 start NAME|all"; cmd_start "$2" ;;
  stop)
    [ -n "${2:-}" ] || die "usage: $0 stop NAME|all"
    if [ "$2" = all ]; then   # spokes first, hub last
      for n in $(vm_names | grep -vx hub || true) $(vm_names | grep -x hub || true); do vm_want "$n" down; vm_stop "$n"; done
    else
      [ -f "$VMS/$2.env" ] || die "no VM $2"
      vm_want "$2" down; vm_stop "$2"
    fi ;;
  rm) [ -n "${2:-}" ] || die "usage: $0 rm NAME"; cmd_rm "$2" ;;
  list|ls) cmd_list ;;
  logs) shift; cmd_logs "$@" ;;
  host) shift; cmd_host "$@" ;;
  console) need_root; [ -n "${2:-}" ] || die "usage: $0 console NAME"
    echo "(Ctrl-] to leave)"; exec socat -,raw,echo=0,escape=0x1d "UNIX-CONNECT:$VMS/$2.serial" ;;
  ssh) need_root; [ -n "${2:-}" ] || die "usage: $0 ssh NAME [CMD]"
    ip=$(node_ip "$2") || die "unknown node $2"; shift 2; lab_ssh_t "$ip" "$@" ;;
  hubctl) need_root; shift; rc=0; lab_ssh_t "$HUB_IP" hubctl "$@" || rc=$?
    case "${1:-} ${2:-}" in
      "tenant add"|"tenant del"|"vm add"|"vm del"|"ip del"|"port add"|"port del"|"fip assoc"|"fip dissoc"|"fip release")
        cmd_edge sync >/dev/null || true ;;
    esac
    if [ "${1:-} ${2:-}" = "vm add" ] && [ "$rc" = 0 ] && edge_on; then   # the real campus address
      cmd_edge status | awk -v g="${3:-}" '$1 == "guest" && $3 == g {sub(/^guest ssh +[^ ]+ +/, ""); print "forwarded:  " $0}'
    fi
    exit "$rc" ;;
  image) shift; cmd_image "$@" ;;
  images) cmd_image list ;;
  capture) need_root; [ -n "${2:-}" ] || die "usage: $0 capture NAME [FILTER]"
    n=$2; shift 2; exec tcpdump -ni "tap-$n" "$@" ;;
  help|-h|--help) awk 'NR > 1 && !/^#/ {exit} NR > 1 {sub(/^# ?/, ""); print}' "$0" ;;
  *) awk 'NR > 1 && !/^#/ {exit} NR > 1 {sub(/^# ?/, ""); print}' "$0"; exit 1 ;;
esac
