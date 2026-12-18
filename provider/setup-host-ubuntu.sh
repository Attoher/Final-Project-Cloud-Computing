#!/usr/bin/env bash
# setup-host-ubuntu.sh: prepare an Ubuntu laptop for the vdc-cluster kit (hub host or spoke host).
# Installs the host packages and Packer, checks nested KVM, and turns suspend off. Does not touch
# the kit or start any VM. Safe to run again.
#
#   sudo provider/setup-host-ubuntu.sh
set -euo pipefail

PACKER_VERSION=1.16.3
PACKER_SHA256=9d625866a239583652e6ea210234abfd6416a27459cd482e5a03a845b9726d6c   # linux_amd64.zip

[ "$(id -u)" = 0 ] || { echo "run as root: sudo $0"; exit 1; }
[ "$(uname -m)" = x86_64 ] || { echo "this script is for x86_64"; exit 1; }

echo "== packages"
had_redis=$(command -v redis-server || true)
apt-get update -q
# kit: qemu, socat, tcpdump, iproute2, iptables; cloud API: python3-venv, redis-server;
# remote PCs: wireguard-tools; our scripts: curl, python3; load test: apache2-utils (ab)
DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
  qemu-system-x86 qemu-utils socat tcpdump iproute2 iptables iputils-arping ethtool \
  openssh-client curl unzip jq python3 python3-venv redis-server wireguard-tools apache2-utils
# the kit runs its own private Redis and only needs the binary
[ -n "$had_redis" ] || systemctl disable --now redis-server

echo "== packer $PACKER_VERSION"
if command -v packer >/dev/null; then
  echo "  already installed: $(command -v packer)"
else
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  curl -fsSL -o "$tmp/packer.zip" \
    "https://releases.hashicorp.com/packer/$PACKER_VERSION/packer_${PACKER_VERSION}_linux_amd64.zip"
  echo "$PACKER_SHA256  $tmp/packer.zip" | sha256sum -c -
  unzip -q "$tmp/packer.zip" packer -d "$tmp"
  install -m 755 "$tmp/packer" /usr/local/bin/packer
fi

echo "== no suspend on lid close or idle (a sleeping laptop takes its VMs down)"
mkdir -p /etc/systemd/logind.conf.d
cat >/etc/systemd/logind.conf.d/50-vdc-no-suspend.conf <<'CONF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
CONF
systemctl reload systemd-logind || echo "  reboot once to apply the lid setting"
if [ -n "${SUDO_USER:-}" ] && command -v gsettings >/dev/null; then
  uid=$(id -u "$SUDO_USER")
  for k in sleep-inactive-ac-type sleep-inactive-battery-type; do
    runuser -u "$SUDO_USER" -- env "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus" \
      gsettings set org.gnome.settings-daemon.plugins.power "$k" nothing ||
      echo "  could not set $k: turn automatic suspend off in Settings > Power"
  done
fi

echo "== check"
fail=0
for c in qemu-system-x86_64 qemu-img packer socat ip tcpdump iptables curl redis-server wg ab; do
  if command -v "$c" >/dev/null; then echo "  ok       $c"; else echo "  MISSING  $c"; fail=1; fi
done
nested=$(cat /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested 2>/dev/null || true)
case $nested in
  Y|1) echo "  ok       nested KVM" ;;
  *)   echo "  MISSING  nested KVM (VT-x/AMD-V in the BIOS, kvm_intel/kvm_amd nested=1)"; fail=1 ;;
esac
if ip route | grep -q '^10\.20\.'; then echo "  WARNING  10.20.x is already routed here: see cluster.conf"; fi
[ "$fail" = 0 ] && echo "ready" || { echo "not ready: see above"; exit 1; }
