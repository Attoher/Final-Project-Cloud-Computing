# Placement: scheduler policy and mode

Owner: Ath Thahir Muhammad Isa Rahmatullah (Role 5, Capacity and placement).

## Decision

| Setting | Value | Where |
|---|---|---|
| `SCHED_DEFAULT` | `spread` | `vdc-cluster/cluster.conf` (kit default, unchanged) |
| `SCHED_MODE` | `active` | `vdc-cluster/cluster.conf`, set with `./cluster.sh sched mode active` |

`spread` puts each new guest on the node with the most room left, away from the tenant's other
guests. In `active` mode its choice is used; in `shadow` (the kit default) it was only logged and
the built-in rule placed the guest.

## Why spread

The demo pulls one spoke laptop at random, and Phase 6.3 asks for replicas spread over container
hosts and the hosts over laptops. A tenant whose guests sit on several laptops loses only part of
them when one laptop goes. `firstfit` and `binpack` fill one node first, so a single pull can take
a whole tenant down.

## The cost: fragmentation

The simulator (`vdc-cluster/scheduler/simulate.py`, the kit's 12-request example) placed fewer
guests with `spread` than with `firstfit`:

| Nodes file | spread placed | firstfit placed | binpack placed |
|---|---|---|---|
| `basic.txt` | 6 | 8 | 8 |
| `full.txt` | 5 | 9 | 5 |
| `noisy.txt` | 5 | 8 | 5 |
| `newnode.txt` | 5 | 5 | 5 |

The trace (`evidence/placement/03-simulator-trace-basic.txt`) shows why. `spread` put the small
guests on every node, so afterwards no node had 1024 MB free in one piece, and the three 1024 MB
requests were refused by the kit's own RAM check on every node. `firstfit` packed the small guests
onto the first nodes and kept one node free for them.

This matters for the container service: a container host is a `medium` VM, exactly 1024 MB. When
spokes are small, `spread` can leave no room for a new container host while the total free RAM
across the cluster would be enough.

## How we live with it

- Spokes are sized so that one container host always fits next to the small guests (to settle
  with Role 1 when the laptops' `SPOKE_MEM` is chosen).
- `hubctl place --mem 1024 --explain` before a demo or load test shows whether a new container host
  still fits, and where.
- Fallback if fragmentation bites: a per-tenant policy, for example
  `hubctl tenant set <tenant> policy firstfit` for tenants whose guests don't need spreading,
  keeping `spread` for the PaaS tenant.

## Evidence

Every file is written by the script of the same name (run as root on the hub host).

| Script (`provider/tests/placement/`) | Evidence (`evidence/placement/`) | Shows |
|---|---|---|
| `01-simulator-spread-vs-firstfit-vs-binpack.sh` | `01-simulator-spread-vs-firstfit-vs-binpack.txt` | the comparison above, four node sets |
| `02-shadow-before.sh` | `02-shadow-before.txt` | mode `shadow`: the policy's choice logged, the built-in rule placing (`by=builtin`) |
| `03-simulator-trace-basic.sh` | `03-simulator-trace-basic.txt` | every decision of `spread` and `firstfit`, with the refusals |
| `04-active-after.sh` | `04-active-after.txt` | mode `active`: the policy places (`by=plugin`) |

Measured on the single-laptop practice cluster (Ubuntu 26.04). To repeat on the team cluster, where the
spread over laptops can be seen.
