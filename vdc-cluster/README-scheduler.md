# Placing guests: the scheduler

Every guest is placed by the hub, when `hubctl vm add` runs. The cloud API, the web console and
the add-ons all end up there. The hub picks the node under its lock, so two requests at the same
moment never take the same free space.

There are two ways to pick:

- **The built-in rule:** the Ready node with the most free RAM, counting what is booked for the
  guests already there (stopped ones too). This is what the kit always did.
- **A placement policy:** a small program (a plug-in) in `/etc/lab/scheduler.d` on the hub. It
  gets the request and every node and answers with the node it picks, plus its ranking and
  reasons. The kit comes with `spread` and `firstfit`. You can write your own; see
  [scheduler/README.md](scheduler/README.md).

Whatever a policy answers, the hub checks it: the node must be Ready and the booked RAM must fit.
If the policy is too slow, crashes, prints nonsense or picks a node it may not use, the hub
places the guest by the built-in rule and writes down why. A bad policy can't overfill a node; it
only loses the decision.


## Modes

`SCHED_MODE` in `cluster.conf`:

| Mode | What happens |
|---|---|
| `off` | only the built-in rule |
| `shadow` (default) | the policy decides too and its choice is logged, but the built-in rule places the guest |
| `active` | the policy places the guest; if it answers `NONE`, the guest is not created |

Shadow mode lets you watch a policy on the real cluster without risk: `hubctl sched log` shows,
for every guest, where the policy would have put it and where it went.

```bash
sudo ./cluster.sh sched mode active        # cluster.conf + the hub; no restart needed
sudo ./cluster.sh sched mode shadow
```

## Which policy decides

1. the request's own: `hubctl vm add ... --policy binpack` (staff only; tenants can't choose)
2. the tenant's: `hubctl tenant set tenant-a policy binpack`, or the API
   `PUT /provider/tenants/tenant-a/placement`
3. otherwise `SCHED_DEFAULT` in `cluster.conf` (`spread`)

The name `builtin` means the built-in rule, so a tenant can be kept on it while the others use a
policy. `hubctl tenant set tenant-a policy default` goes back to `SCHED_DEFAULT`.

## The policies in the kit

| Policy | Picks |
|---|---|
| `spread` | the node with the most room left (booked and, once the spokes report it, measured), away from the tenant's other guests and above all from guests of the same group; skips overloaded nodes once the spokes report steal and pressure |
| `firstfit` | the first node the kit allows, in list order: a baseline to compare with |

`scheduler/binpack.py` (fill the fullest node that still fits) is an example to install with
`sched install` (it needs `python3` on the hub); the `binpack` in the examples below assumes that.

## Groups and hints

```bash
hubctl vm add tenant-a web1 --image alpine --group web
hubctl vm add tenant-a web2 --image alpine --group web     # spread keeps it off web1's node
hubctl vm add tenant-a db1 --image alpine --hint disk=ssd   # for a policy that reads hint_disk
```

A group belongs to its tenant: two tenants can both use `web` without affecting each other.
Hints are free `KEY=VALUE` words for your own policies; the kit's policies ignore them.

## Seeing what it does

| Command (on the hub, or `./cluster.sh hubctl ...` on the main PC) | Shows |
|---|---|
| `hubctl place --mem 1024 [--tenant T] [--group G] [--policy P] --explain` | where a guest would go now, with the ranking; books nothing |
| `hubctl vm placement NAME` | how a guest's node was chosen, kept for as long as the guest exists |
| `hubctl sched log [-n 50]` | one line per decision: policy, mode, where it went, by which rule, what the policy chose, what the built-in rule chose, why a policy was not used |
| `hubctl sched list` | mode, default policy, the plug-ins, tenant policies |
| `hubctl sched input --mem 1024 [--tenant T] ...` | the exact input a plug-in gets now (to test it offline) |
| `hubctl sched check POLICY` | runs a plug-in once on the live state and checks its answer |

An example `place --explain`:

```
POLICY spread
MODE active
BUILTIN hub
PLUGIN /etc/lab/scheduler.d/spread.sh
CHOICE hv201
RANK hv201 77.2 mem=74 cpu=50 steal=85 psi=90 spread=100
RANK hub 70.8 mem=80 cpu=50 steal=85 psi=90 spread=15
RANK hv101 63.5 mem=48 cpu=50 steal=85 psi=90 spread=40
SKIP hv102 kit: not_ready_seen_45s_ago
PLACE hv201 plugin
```

`PLACE` says where the guest goes and which rule placed it: `plugin`, `builtin`, `forced`
(`--node`), or `none`. `FALLBACK <reason>` appears when the policy was not used.

The log is `/var/log/lab/scheduler.log` on the hub; the explanation of each guest is in
`/var/lib/lab/placement/<guest>`.

## Your own policy

```bash
cd scheduler
cp template.sh mypolicy.sh                  # edit between the EDIT lines
./test-plugin.sh ./mypolicy.sh              # the rules
./simulate.py --nodes examples/basic.txt --requests examples/requests.txt ./mypolicy.sh ./spread.sh
cd ..
sudo ./cluster.sh sched install scheduler/mypolicy.sh
sudo ./cluster.sh hubctl tenant set tenant-a policy mypolicy   # one tenant first
sudo ./cluster.sh hubctl sched log                             # shadow mode: compare
```

`sched install` checks the plug-in against the examples, keeps it in the kit
(`hub/rootfs/etc/lab/scheduler.d/`, so a rebuilt hub has it too), copies it to the hub and runs it
there once on the live state. `sched remove POLICY` takes it away again; the default policy can't
be removed. `sched list` shows what the hub has.

A plug-in in Python needs `python3` on the hub (`apk add python3`); `sched install` tells you if it
can't run there.

## Through the API

| Endpoint | Who | What |
|---|---|---|
| `POST /tenant/vms` with `"placement": {"group": "web", "hints": {"disk": "ssd"}}` | consumer | group and up to 4 hints for the policy |
| `POST /tenant/placement/preview` `{"flavor", "image", "placement"}` | consumer | whether a VM fits now and which rule would place it; no node names |
| `GET /provider/placement` | provider | mode, default policy, plug-ins, tenant policies |
| `PUT /provider/tenants/{name}/placement` `{"policy": "binpack"}` | provider | a tenant's policy (`default` to go back); audited |
| `POST /provider/placement/candidates` `{"mem_mb", "vcpus", "tenant", "policy", "placement"}` | provider | `place --explain` as JSON |
| `GET /provider/vms/{name}/placement` | provider | how a VM was placed |
| `GET /provider/placement/log?n=50` | provider | the decisions |
| `GET /audit/placement?n=50` | auditor | the decisions, read only |

A finished `vm.create` job shows the policy, the mode and the rule that placed the VM in its
result. A preview is not a promise: the node is chosen again when the VM is created, and the
cluster may have changed in between.

## Settings

In `cluster.conf`; `./cluster.sh update hub` (or `sched mode`) brings them to the hub:

| Setting | Default | |
|---|---|---|
| `SCHED_MODE` | `shadow` | `off`, `shadow` or `active` |
| `SCHED_DEFAULT` | `spread` | the policy when neither the request nor the tenant names one; `builtin` = the built-in rule |
| `SCHED_TIMEOUT` | 5 | seconds a plug-in may take; after that the built-in rule places the guest |
| `HUB_SCHEDULABLE` | `yes` | the hub is a node too |
| `GUEST_HOST_RESERVE` | 512 | MB of each node never booked for guests |

On a hub that has never received these settings, `SCHED_MODE` counts as `off`.

## What the policies see today

The hub knows each node's RAM and CPUs, whether it is Ready, and every guest placed on it, with
its tenant, group, RAM and vCPUs. The spokes do not report measured load yet, so steal, pressure,
measured free RAM and free disk reach the policies as unknown (`-`). `spread` counts unknown as
average and still spreads by booked RAM, tenant and group. When the spokes send telemetry, the
same policies use it without any change.

## When it doesn't work

| What you see | Look at |
|---|---|
| `sched log` shows `fallback=no_answer_within_5s` | the plug-in is too slow; raise `SCHED_TIMEOUT` or make it faster |
| `fallback=no_CHOICE_or_NONE_(exit_status_127...)` | it can't run on the hub: a missing interpreter (`python3`) or a Windows line ending in the first line |
| `fallback=chose_hv102,_which_the_kit_does_not_allow` | the plug-in picked a node with `safe=0`; see `hubctl sched input` |
| `error: placement policy spread: no node fits ...` | active mode and the policy said `NONE`; `hubctl place --explain` shows why |
| `fallback=no_plug-in_'binpack'_in_/etc/lab/scheduler.d` | a tenant or `SCHED_DEFAULT` names a policy the hub doesn't have; `sched install` it or change the name |
