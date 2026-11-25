# Writing a placement policy

When a guest is created, the hub has to decide which spoke runs it. In vdc-cluster that
decision can be made by a placement plug-in: a small program that gets the request and every
node (with its bookings and its telemetry) on standard input, and prints the node it picks. Any
language works. How the cluster uses plug-ins (modes, commands, the API) is in
[README-scheduler.md](../README-scheduler.md); this folder is for writing and testing them.

| File | |
|---|---|
| `template.sh` | start here for a plug-in in sh + awk (runs on the hub as it is) |
| `template.py` | start here for a plug-in in Python 3 (stdlib only) |
| `spread.sh` | reference policy and the kit's default: real headroom, low steal and pressure, away from the tenant's other guests and from guests of the same group (a link to the hub's copy) |
| `binpack.py` | example: fill the fullest node that still fits |
| `firstfit.sh` | baseline: the first node the kit allows, no telemetry (a link to the hub's copy) |
| `test-plugin.sh` | checks that a plug-in keeps the rules below |
| `simulate.py` | replays a burst of requests with one or more plug-ins and compares them |
| `examples/` | inputs: `basic`, `noisy` (an overloaded PC), `full`, `newnode` (no telemetry yet), and `requests.txt` for the simulator |

## Trying it

```bash
./spread.sh < examples/noisy.txt
./test-plugin.sh ./spread.sh
./simulate.py --nodes examples/basic.txt --requests examples/requests.txt ./spread.sh ./binpack.py ./firstfit.sh
```

To write your own, copy a template and change only the part between the `EDIT` lines:

```bash
cp template.sh mypolicy.sh            # or template.py
./mypolicy.sh < examples/basic.txt
./test-plugin.sh ./mypolicy.sh
./simulate.py --nodes examples/basic.txt --requests examples/requests.txt --trace ./mypolicy.sh
```

## Input

Plain text on standard input, one line per item, `key=value` words separated by spaces.
Lines starting with `#` are comments. The first line is `# vdc-sched 1`, the format version.

```
# vdc-sched 1
REQUEST name=web1 tenant=tenant-a mem=1024 vcpus=1 disk=4096 image=alpine
NODE name=hv101 host=1 link=local safe=1 why=- age=4 cpus=2 mem_total=1977 ... kvm=yes
NODE name=hv102 host=1 link=local safe=0 why=booked_ram_610<1024 ...
```

**REQUEST**, the guest to place:

| Key | |
|---|---|
| `name`, `tenant`, `image` | the guest's name, its tenant, its image (`-` when not known, e.g. `hubctl place`) |
| `mem` | RAM, MB |
| `vcpus` | vCPUs |
| `disk` | disk size, MB |
| `policy` | the policy asked for (this plug-in's name) |
| `group` | the placement group (`vm add --group`, API `placement.group`), or `-` |
| `hint_<key>` | hints from the request (`--hint key=value`, API `placement.hints`) |

**NODE**, one line per node that could run guests (the hub too, if `HUB_SCHEDULABLE=yes`).
A value of `-` means unknown, e.g. a node that joined a moment ago.

| Key | Unit | |
|---|---|---|
| `name` | | hub, hv101, ... |
| `host` | | the lab PC it runs on (host ID) |
| `link` | | `local` (same switch as the hub) or `wg` (another subnet, WireGuard) |
| `safe` | 0/1 | 1 = the kit's own checks pass: Ready, fresh telemetry, the booked RAM fits |
| `why` | | why `safe=0`, else `-` |
| `age` | s | how old the telemetry is |
| `cpus`, `mem_total` | count, MB | what the node has |
| `reserve` | MB | RAM never given to guests (`GUEST_HOST_RESERVE`) |
| `booked_mem`, `booked_vcpus` | MB, count | what the guests placed here were given, running or stopped |
| `guests`, `running` | count | guests placed here; of those, running |
| `tenant_guests` | count | guests of this request's tenant on this node |
| `host_tenant_guests` | count | the same on the whole PC (`host`) |
| `group_guests` | count | guests of the same tenant and group on this node |
| `host_group_guests` | count | the same on the whole PC (`host`) |
| `mem_avail` | MB | measured free RAM (`MemAvailable`), already minus guests placed since the last sample |
| `cpu_busy`, `steal` | % | CPU use of the node; time it waited for the PC underneath (high = the PC is overloaded) |
| `load1` | | load average, 1 minute |
| `psi_cpu`, `psi_mem`, `psi_io` | % | pressure stall information, avg10 (`/proc/pressure/*`) |
| `disk_free` | MB | free space for guest disks |
| `kvm` | yes/no | KVM works inside the node; `no` = guests would be emulated, very slowly |

New keys may be added later. Ignore keys you don't know, and don't rely on the order.

The spokes do not send telemetry yet, so on the cluster `link`, `mem_avail`, `cpu_busy`, `steal`,
`load1`, the `psi_*` keys, `disk_free` and `kvm` are `-` for now; `running` counts the guests not
stopped on purpose. A policy should treat `-` as unknown (see `newnode.txt`). The examples carry
values, so you can write policies that use them already.

**Booked or measured.** The booked values come from the hub's own records. They are exact and
up to date, and they include stopped guests and guests that are still booting. The measured
values come from the spoke every 10 seconds. They show what really happens (load, a busy PC
underneath, memory a guest really uses), but they lag. A good policy uses the booked values as
limits and the measured ones to choose. The kit already applies the most important booked limit
itself: that is `safe`.

## Output

On standard output:

| Line | |
|---|---|
| `CHOICE NODE` | the node for the guest. Exactly one, and only a node with `safe=1`; exit status 0 |
| `NONE REASON` | no node fits; exit status 2 |
| `RANK NODE SCORE part=value ...` | optional: the nodes you considered, best first |
| `SKIP NODE REASON` | optional: the nodes you left out, and why |

`RANK` and `SKIP` lines go into the hub's `scheduler.log` and into `hubctl place --explain`, so
they are the explanation of the decision. Print nothing else on standard output. Debug output
goes to standard error.

## Rules

- **Answer within 5 seconds.**
- **Have no side effects.** Don't change anything on the hub or the nodes; only decide.
- **Be deterministic.** The same input gives the same answer (break ties by name, not at random), so the explanation matches what happened.
- **Choose only nodes with `safe=1`.** The hub checks the answer again. A plug-in that times out, crashes, prints no `CHOICE`/`NONE`, or picks a node it may not use is ignored: the hub uses its built-in policy for that request and writes why into `scheduler.log`. A bad plug-in can't overfill a node; it only loses the decision.

`test-plugin.sh` checks all of these except side effects.

## In the cluster

```bash
hubctl sched input --tenant tenant-a --mem 1024 > now.txt   # on the hub: the live input
./mypolicy.sh < now.txt                                      # your plug-in on the real state
sudo ./cluster.sh sched install mypolicy.sh                  # main PC: check, keep in the kit, copy to the hub
```

`sched install` runs `test-plugin.sh`, keeps the file in `hub/rootfs/etc/lab/scheduler.d/` (so a
rebuilt hub has it too), copies it to the hub and runs it there once on the live state. The rest
(shadow and active mode, policies per tenant, the API) is in
[README-scheduler.md](../README-scheduler.md).

The hub has `sh` and BusyBox `awk`. Python plug-ins need `apk add python3` on the hub. On any
PC they run in `simulate.py`.

## The simulator

`simulate.py` places the requests of `--requests` one after another on the nodes of `--nodes`.
For each request it marks the nodes safe or not as the hub would, runs the plug-in, checks the
answer and books the guest. Then it changes the chosen node's telemetry: RAM in use, CPU busy,
a little more steal. The next request sees a fuller node. How much each guest changes is in
`MODEL` at the top of the file.

The comparison at the end shows, per plug-in:

| Column | |
|---|---|
| PLACED | how many requests found a node |
| NODES USED | how many nodes got a new guest |
| RAM SPREAD | how unevenly RAM is booked across the nodes |
| MAX STEAL | the busiest PC |
| MS/DECISION | time per decision |

With `examples/basic.txt` and `examples/requests.txt`, `spread` places fewer guests than
`binpack`: it spreads the small guests so evenly that no node has room for a 1 GB guest later.
Spreading helps against noisy neighbours and failures; packing keeps room for big guests.
Finding a policy that does both is a good exercise.

## Exercises

1. Run `template.sh` on `examples/full.txt`. It chooses hv103, which has no KVM. Add a filter
   for it.
2. In `examples/noisy.txt`, `template.sh` ranks hv201 almost as high as hv102, although its PC
   is overloaded. Add a score part for steal (not a filter) so that hv201 drops well behind.
   Compare with `spread.sh`, which filters it out at 30 % steal.
3. Write a policy that keeps a tenant's guests on different nodes where it can, like `spread.sh`,
   but places as many guests from `requests.txt` as `binpack.py`. Check it with `simulate.py`.
4. Anti-affinity: never put two guests of one tenant on the same PC (`host_tenant_guests`).
   What happens to the number of guests placed?
5. Change `MODEL` so that each guest costs more CPU, and compare the policies again.
