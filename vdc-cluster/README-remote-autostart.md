# Remote PCs and starting again after a reboot

This covers two things the main README leaves out: spokes on PCs that sit in another campus
subnet, and bringing the lab back by itself after a PC restarts.


## PCs on another subnet

With `UPLINK_NIC` (see "More than one PC" in `README.md`) every PC plugs a spare NIC into the
same switch. A PC in another room or building usually can't do that: it only has its normal
campus connection, in a different subnet, maybe behind NAT.

Such a PC joins through WireGuard instead. It opens an encrypted tunnel to the main PC's campus
address, and the underlay frames travel inside it as VXLAN:

```
 remote PC (host 3)                                             main PC (host 1)
 br-under 10.20.3.1                                             br-under 10.20.1.1
   ├─ hv301 ─┐                                                    ┌─ hub, hv101 ...
   └─ hv302 ─┴─ vdc-vx1 ═ vdc-wg ══ campus, UDP 45820 ══ vdc-wg ═ vdc-vx3
                       10.19.0.3                        10.19.0.1
```

For the hub and the spokes nothing changes. A spoke on the remote PC gets its usual address
(hv301 is 10.20.3.101), joins the hub in the same way and runs the same guests. Only the
cable is replaced by a tunnel.

### What you need

- `wireguard-tools` on both PCs (`sudo apt install wireguard-tools`). The kernel's WireGuard
  comes with Linux 5.6 and newer. On an older kernel, install `wireguard-go` as well and the kit
  uses that instead.
- The remote PC must reach the main PC's campus address on UDP 45820. Only the remote PC opens
  the connection, so it can sit behind NAT, and the main PC never needs to reach it.
- Nested KVM on the remote PC, as for any PC that runs spokes.

### Adding a remote PC

On the main PC, give the new PC a host ID and make its bundle:

```bash
sudo ./cluster.sh host export vdc-host-pc3.tar --remote 3
```

This makes a WireGuard key pair for PC 3 and registers it as a peer. The bundle holds the
kit, the spoke image, the join token, the lab's SSH key and PC 3's WireGuard key. Copy it only
to that PC. The command prints the line to run there, with the main PC's campus address
filled in.

On the remote PC:

```bash
mkdir vdc-cluster && tar xf vdc-host-pc3.tar -C vdc-cluster && cd vdc-cluster
sudo ./cluster.sh host init 3 --wg <main PC address>
sudo ./cluster.sh net-up                  # the tunnel and br-under
sudo ./cluster.sh mtu-check               # do 1600-byte frames reach the hub?
sudo ./cluster.sh spoke add 2             # hv301, hv302
sudo ./cluster.sh autostart on            # tunnel and spokes come back after every reboot
```

If the main PC listens on another port, write it after the address: `--wg <address>:51000`.

The remote PC itself is not a node: it only joins the underlay. The spoke VMs it runs (hv301,
hv302) join the hub like any other spoke, show up in `hubctl nodes` and run the guests.

### After a reboot of the remote PC

With `autostart on`, every power on runs `boot` (see
[Starting again after a reboot](#starting-again-after-a-reboot)). On a remote PC that means:

1. `br-under`, the WireGuard tunnel to the main PC and its VXLAN port come up.
2. The spoke VMs that ran before start again. A spoke you stopped with `./cluster.sh stop hv302`
   stays off; the `BOOT` column of `./cluster.sh list` shows which is which.
3. If the main PC or the hub is not up yet, the tunnel and the spokes keep trying and join as
   soon as they can. It doesn't matter which PC comes up first.
4. Once a spoke is back, its guests start again by themselves, except those stopped on purpose.

At power off, `shutdown` stops the spoke VMs cleanly instead of killing them.

`boot` starts only spokes that already exist. It never creates them, so a new remote PC needs
`spoke add` once, as above.

To check after a reboot:

| Where | Command | Expect |
|---|---|---|
| remote PC | `sudo ./cluster.sh host show` | a handshake a few seconds old |
| remote PC | `sudo ./cluster.sh list` | the spokes `running` |
| remote PC | `sudo ./cluster.sh autostart status` | `autostart on`, and what starts at boot |
| main PC | `sudo ./cluster.sh host remote list` | PC 3 with a recent handshake |
| main PC | `sudo ./cluster.sh hubctl nodes` | hv301 and hv302 `Ready` |

### Checking the tunnel

On the main PC, `host remote list` shows every remote PC and when it last talked:

```
PC   UNDERLAY     TUNNEL       ENDPOINT                 HANDSHAKE  RX / TX
3    10.20.3.1    10.19.0.3    <campus address>:43083   12s ago    1.2M / 3.4M
```

`ENDPOINT` is where PC 3's packets come from. Behind NAT this is the router's address, not the
PC's own. A handshake older than about two minutes means the PC is off or can't get through.

On the remote PC, `host show` prints the same from its side, and `list` shows the uplink as
`WireGuard to <address>`.

### Removing a remote PC

```bash
sudo ./cluster.sh host remote del 3       # main PC
```

The peer and its VXLAN port go away and PC 3's key stops working, even if someone still has
the bundle. Its spokes stay in `hubctl nodes` as `NotReady` until you remove them with
`./cluster.sh hubctl node del hv301`.

To bring the PC back, export a new bundle (`host export ... --remote 3`). It holds a new key,
so the old bundle can't be used again. On the remote PC, unpack the new bundle over the old
folder and run `net-up`.

If the main PC's campus address changes, run `host init 3 --wg <new address>` again on each
remote PC, then `net-up`.

### Speed and frame size

The underlay carries 1600-byte frames, and the campus network usually carries 1500. The
tunnel's outer packets are then split in two on the way, and that costs some speed. It
doesn't break anything: `mtu-check` passes, and guests keep their normal MTU. Lab traffic
(SSH, package installs, web servers) doesn't notice. Large copies between a guest on a remote
PC and the hub are slower than over a switch.

### Settings

In `cluster.conf` (the same on every PC):

| Setting | Default | |
|---|---|---|
| `WG_PORT` | 45820 | UDP port on the main PC for the remote PCs |
| `WG_NET` | 10.19.0 | tunnel addresses: main PC `.1`, PC *n* `.`*n* |
| `WG_KEEPALIVE` | 25 | seconds between keepalives, so a NAT on the way keeps the tunnel open |

In `host.conf` of a remote PC, written by `host init ID --wg ADDRESS`:

| Setting | |
|---|---|
| `WG_ENDPOINT` | the main PC's campus address, optionally `:PORT` |

If 10.19.0.x is already used on your campus, pick another `WG_NET` on every PC.

### What it changes on the PCs

| Change | Where | Added by | Removed by |
|---|---|---|---|
| interface `vdc-wg` (WireGuard) | both PCs | `net-up`, `up`, `boot` | `net-down`, `host remote del` (main PC, last one) |
| a `vdc-vx<ID>` port of `br-under` per remote PC | both PCs | `net-up`, `up`, `boot` | `net-down`, `host remote del` |
| iptables `INPUT` accept for UDP 45820 | main PC | `net-up` | `net-down` |
| iptables `INPUT` accept for VXLAN (UDP 4789) on `vdc-wg` | both PCs | `net-up` | `net-down` |
| keys `state/wg/pc<ID>.key`, `.pub` | `state/` | `host remote add`, `host export --remote` | `host remote del` |

The `INPUT` rules let the tunnel through when the PC's own firewall (ufw, firewalld) drops
everything else. If the campus network itself blocks UDP 45820 towards the main PC, ask for it
to be opened, or pick a `WG_PORT` that is allowed.

### When it doesn't work

| What you see | Look at |
|---|---|
| `HANDSHAKE never` on the main PC | The remote PC can't reach `<main PC address>:45820/udp`. Check its `WG_ENDPOINT` (`host show`), the campus firewall, and ufw on the main PC (`net-up` adds a rule, but a firewall started later may sit in front of it). |
| handshake ok, `mtu-check` fails on small pings too | `net-up` on both PCs. Check that the main PC lists the PC (`host remote list`). |
| `state/wg/pc3.key ... missing` | The folder was unpacked from a bundle without `--remote 3`. Export it again with `--remote`. |
| `this kernel has no WireGuard module` | Use a newer kernel, or `apt install wireguard-go`. |
| works, then stops after the main PC got a new address | `host init <ID> --wg <new address>` and `net-up` on the remote PC. |


## Starting again after a reboot

Every PC remembers what was running. `boot` starts the same things again, and `shutdown`
powers everything off cleanly without forgetting.

```bash
sudo ./cluster.sh shutdown     # before switching the PC off: spokes, then the hub, cleanly
sudo ./cluster.sh boot         # after switching it on: everything that ran before
```

`boot` on the main PC does this, in order:

1. `br-under`, the uplink NIC and the WireGuard tunnels
2. the hub, followed until it answers
3. the spokes of this PC
4. the edge (campus ports, floating IPs, routes to the tenants)
5. the cloud API

On another PC it does steps 1 and 3. If the hub is not up yet, its spokes keep trying and join
as soon as it is. Guests start again by themselves once their spoke is back, except those that
were stopped on purpose.

### What it remembers

| Item | Comes back after `boot` unless |
|---|---|
| a VM (hub or spoke) | you stopped it with `./cluster.sh stop NAME` (or `stop all`) |
| the edge | you turned it off with `edge down`, or `EDGE=no` in `cluster.conf` |
| the cloud API | you stopped it with `cloud stop` (see `CLOUD_AUTOSTART` below) |

`start`, `up`, `edge up` and `cloud start` mark the item to come back. `shutdown` stops
everything without changing these marks. That is the difference between `shutdown` and
`stop all`: after `stop all`, nothing comes back at the next `boot`.

`./cluster.sh list` shows the mark of each VM in the `BOOT` column. `autostart status` shows all
of them:

```
autostart  on (/etc/systemd/system/vdc-cluster.service, active)
at boot this PC starts:
  underlay   br-under, uplink none, WireGuard for PC(s) 3
  hub        start
  hv101      start
  hv102      stays off (stopped on purpose)
  edge       up
  cloud API  start (it was running)
```

### Automatically at power on and off

```bash
sudo ./cluster.sh autostart on       # once, on every PC that should come back by itself
sudo ./cluster.sh autostart status
sudo ./cluster.sh autostart off
```

`autostart on` installs one systemd unit, `vdc-cluster.service`. At power on it runs `boot`,
and at power off it runs `shutdown`, so the VMs get a clean shutdown instead of being killed.
The unit becomes active at once. If the lab already runs, `boot` finds everything running and
leaves it alone. `autostart off` removes the unit. The lab keeps running, and nothing starts
at the next power on.

The unit's output goes to `logs/cluster.log` like any other run, and to
`journalctl -u vdc-cluster`.

On a PC without systemd, `autostart on` tells you so. Call the two commands from the PC's own
start and stop scripts instead, for example `@reboot /path/to/vdc-cluster/cluster.sh boot` in
root's crontab.

### The cloud API

`CLOUD_AUTOSTART` in `cluster.conf` decides whether `boot` starts the API:

| Value | |
|---|---|
| `last` (default) | only if it was running before (`cloud start` yes, `cloud stop` no) |
| `yes` | always, if it is installed |
| `no` | never; start it by hand with `cloud start` |

The API starts after the hub answers, so its first jobs don't fail. `cloud enable` (systemd
units for the API alone) still works, but it starts the API at boot even before the hub is up.
Use either `cloud enable` or `autostart on`, not both. `boot` sees the API's own units and
leaves them alone.

### Several PCs

Turn `autostart on` on every PC. The order in which they come up doesn't matter: a spoke whose
hub is not there yet keeps trying. A remote PC's tunnel also waits for the main PC and
connects once it answers.

### What it adds outside the folder

| Change | Added by | Removed by |
|---|---|---|
| `/etc/systemd/system/vdc-cluster.service` | `autostart on` | `autostart off` |

The marks themselves stay in the folder: `WANT=` in `state/vms/<name>.env`, and
`state/edge.want` and `state/cloud.want`.
