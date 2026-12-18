# Runbook: capacity and placement

Owner: Ath Thahir Muhammad Isa Rahmatullah (Role 5, Capacity and placement). The steps that join or rejoin a laptop (host bundle,
`host init`, `net-up`, `spoke add`) belong to Role 1's part of the runbook; this part is what
happens to capacity, placement and container hosts around them.

Commands with `./cluster.sh` run in the kit folder on the hub host, as root. The scripts in
`provider/capacity/` log in with a tenant account (`VDC_USER`, `VDC_PASS`) through the portal
(`VDC_URL`, default `http://127.0.0.1:8080`), except `orphans.sh`, which runs on the hub host as
root.

| Script | What it does |
|---|---|
| `provider/capacity/scale-down.sh` | lists a tenant's container hosts; deletes the empty ones (`--apply`), keeps `--keep N` warm; flags hosts that don't answer as `LOST` |
| `provider/capacity/orphans.sh` | finds guests a spoke still holds but the hub forgot, and removes them (`--apply`) |
| `provider/tests/capacity/04-lost-laptop.sh [SPOKE]` | rehearses "Recover after a laptop is lost" end to end on one spoke and writes the evidence; run it before the demo |

## Settings we chose

| Setting | Value | Where | Why |
|---|---|---|---|
| placement policy | `spread` | `SCHED_DEFAULT` in `cluster.conf` | see `placement.md` |
| placement mode | `active` | `SCHED_MODE` in `cluster.conf` | the policy places, not only logs |
| container hosts per tenant | 2 | `--max-hosts` of vdc-containers (`VDC_MAX_HOSTS` in `vdc.sh`) | matches the default tenant quota (below) |
| size of a container host | `medium`, 1024 MB, 2 vCPU | `--host-flavor` (default) | 768 MB for containers after the 256 MB the host keeps |

Three limits stop a tenant from getting more container hosts, whichever comes first:

1. `--max-hosts` (2): the add-on refuses with `no container host has N MB free, and the tenant has
   the most hosts allowed (2)`.
2. The tenant's quota. The default quota is 2048 MB and 4 vCPU, which is exactly two `medium`
   hosts, so `--max-hosts 3` would only move the refusal to the cloud API (`quota exceeded`). The
   PaaS tenant needs a bigger quota (`PUT /provider/tenants/{name}/quota`) before `--max-hosts`
   goes up.
3. Free RAM on the Ready spokes: a new host needs 1024 MB on one node. When none has it, the
   policy answers `NONE` and the VM is not created (`hubctl place --mem 1024 --explain` shows it
   beforehand).

## Scale up: a new container host

Nothing to do by hand. When a container fits on none of the tenant's hosts, the add-on creates a
host (a `medium` VM of the tenant), the hub places it with `spread`, Docker is installed, and the
container starts on it. Measured on the practice cluster: 70 s (Ubuntu) to 80 s (WSL) from the request to the
running container. A host can also be added ahead of time (Container hosts → Add a host, or
`POST /addon/containers/hosts`), for example before the load test.

Check where it went: `./cluster.sh hubctl vms`, and why: `./cluster.sh hubctl vm placement <host>`.

## Scale down: removing empty container hosts

1. Dry run, to see what would go:
   `VDC_USER=<tenant user> VDC_PASS=... provider/capacity/scale-down.sh`
2. Delete: the same with `--apply`. Each host is deleted through the add-on
   (`DELETE /addon/containers/hosts/{name}`), which deletes its VM, so its VM-hours stop.
3. To keep one warm host for the next scale-up (no wait of over a minute): `--keep 1`.

Safe by construction: a host is only deleted when it is `ready` and runs nothing, and the add-on
itself refuses a host that still runs a container (`ctr-tenant-a-1 still runs web`, HTTP 409).
The add-on places containers on the fullest host that still fits, so containers gather on few
hosts and the others empty out.

The PaaS scaling loop (Part 2, `paas/router/paasrouter.py autoscale`) runs the same procedure
after it removes replicas: empty `ready` hosts are deleted through the add-on, keeping
`--keep-hosts` (default 1) warm.

## Add a laptop

1. Role 1 joins it and adds its spokes; `./cluster.sh hubctl nodes` shows them `Ready`.
2. `./cluster.sh hubctl place --mem 1024 --explain`: the new spokes should be ranked first, since
   `spread` prefers the node with the most room. New container hosts and VMs go there from now on.
3. Guests that already run are not moved: the kit has no migration. To spread an app onto the new
   laptop, scale it up (new replicas land there) and then down, or recreate its hosts.
4. Team log line.

## Remove a laptop (planned)

1. List what runs on its spokes: `./cluster.sh hubctl vms | awk '$3 ~ /^hv3/'` (host 3's spokes
   are `hv3NN`).
2. For each container host there: scale the apps up first, so replicas exist elsewhere, then
   delete the containers on that host, then run `scale-down.sh --apply` to delete the empty host.
   Other VMs: their tenant recreates them (the kit can't move a VM).
3. On that laptop: `./cluster.sh rm hvNNN` for each spoke (it refuses while the spoke still has
   guests), then the laptop can leave.
4. Team log line.

`spread` sends new guests to the node with the most room, and a laptop being emptied soon has the
most room. Do steps 2 and 3 quickly, or stop its spokes first if what runs there may go down.

## Recover after a laptop is lost (the laptop pull)

Rehearsed on the practice cluster, by powering a spoke off while a container host ran on it
(`evidence/capacity/04-lost-laptop.txt`).

1. **Notice.** 15 to 30 s after the laptop goes, `./cluster.sh hubctl nodes` shows its spokes
   `NotReady`, and the policy skips them (`SKIP hv101 kit: not_ready_seen_...`). The add-on still
   lists the host as `ready` and its containers as `running`; only the live state is `unknown`.
   `scale-down.sh` shows such a host as `LOST`.
2. **Recover capacity.** As the tenant, delete the containers that ran on the lost host
   (`DELETE /addon/containers/{name}`: the add-on can't reach the host and says "the container
   goes with the host"), then the host (`DELETE /addon/containers/hosts/{name}`). Both work while
   the spoke is off; the hub forgets the VM and its address. The tenant is back under
   `--max-hosts`, so the next container can make a new host on a Ready spoke.
3. **Recreate the workload.** The PaaS or the IaC brings the replicas back (Part 2). Before that,
   `./cluster.sh hubctl place --mem 1024 --explain` says whether a new host fits anywhere. If it
   says `NONE`, the remaining laptops are full: free RAM (scale other apps down, `scale-down.sh
   --apply`), or let the replicas share the hosts that are left.
4. **When the laptop comes back.** Its spokes rejoin by themselves (or `./cluster.sh start
   hvNNN`). They still hold the deleted guests as stopped domains, which the hub no longer knows
   and does not start again. Remove them as soon as its spokes are `Ready` again
   (`./cluster.sh hubctl nodes`), also when the guest was already recreated under the same name on
   another spoke: `provider/capacity/orphans.sh`, then
   `provider/capacity/orphans.sh --apply`. Run too early, it checks only the Ready spokes and
   finds nothing on the returning one (it says which spokes it did not check); this happened in
   the Part 2 rehearsal 20 s after `start` (`evidence/router/prev-run-wsl(archived)/05-laptop-pull.txt`, B6 and B6b).
   Then `./cluster.sh update spokes` (see "A spoke that was off during an update").
   Right after the spoke is `Ready`, a new container host on it may fail to pull its image
   (`Run 'docker run --help'`); half a minute later the same request works. Retry it, or wait
   30 s before you put new containers there. Seen once in a rehearsal run on 2026-12-18;
   `04-lost-laptop.sh` retries once by itself.
   Skipping this step breaks the next scale-up: the add-on reuses host names (`ctr-<tenant>-N`),
   `spread` sends the new host to the returned laptop (it has the most room), and the spoke
   refuses with `guest ctr-<tenant>-N already exists`.
5. Team log line, with the times.

Measured in the rehearsal: the spoke was `NotReady` 19 s after it went off, and steps 1 and 2 were
done 48 s after it went off. Recreating the workload (step 3) is Part 2's, and takes about a minute
more when it needs a new container host.

## After the hub host restarts

The hub host is never pulled, but it can reboot (a power cut, a Windows update under WSL). Then
the guests come back `shut off`, the container hosts among them, and nothing starts them again:
`scale-down.sh` shows the host as `LOST` although its laptop is there
(`evidence/capacity/05-hub-restart.txt`).

1. Bring the kit up (`vdc start` on our practice cluster; on the team cluster, Role 1's start
   steps).
2. `./cluster.sh hubctl vms`: container hosts in state `shut off`.
3. Start each as its tenant: `POST /tenant/vms/<host>/start` (or Start in the portal). SSH
   answers after about 30 s; the containers come back by their Docker restart policy.
4. Do **not** use the lost-laptop recovery here: it would delete a host whose containers come
   back by themselves. A host is lost only when its spoke is `NotReady`.
5. Containers that were left in `error` before the restart stay so: delete them.

## Evidence

Every file is written by the script of the same name; run it again to renew the file, for example
`sudo provider/tests/capacity/01-scale-up-second-host.sh`. The first run asks for the tenant user's
password and keeps it in `provider/state/` (root only, not in git). Each script makes what it
needs and ends with `OK` or `FAILED`.

| Script (`provider/tests/capacity/`) | Evidence (`evidence/capacity/`) | Shows |
|---|---|---|
| `01-scale-up-second-host.sh` | `01-scale-up-second-host.txt` | a container that fits no host makes a second one, placed by `spread` (`by=plugin`) |
| `02-limit-max-hosts.sh` | `02-limit-max-hosts.txt` | the third host refused by `--max-hosts` |
| `03-scale-down.sh` | `03-scale-down.txt` | `scale-down.sh`: dry run, `--keep 1`, the add-on refusing a busy host, `--apply` |
| `04-lost-laptop.sh` | `04-lost-laptop.txt` | the whole recovery: NotReady, `LOST`, capacity back, orphan removed, the host name reused on the returned spoke |
| `05-hub-restart.sh` (right after a reboot) | `05-hub-restart.txt` | the container host is `shut off`; started again through the API |

The placement evidence is listed in `placement.md`, Part 2's laptop pull in
`paas/router/README.md`. The runs on the WSL practice cluster are in
`evidence/capacity/prev-run-wsl(archived)/`.

Taken on the single-laptop practice cluster (Ubuntu 26.04), where "a laptop" is one spoke VM powered off.
To repeat on the team cluster with a real laptop pull.

## A spoke that was off during an update

`./cluster.sh update spokes` copies the lab scripts only into the spokes that run at that moment
(`logs/update.log`: `No route to host` for the others). A spoke started later keeps the old
scripts, joins as `Ready`, and the policy places guests on it, but every guest fails there:
`error: lab-guest add: unknown option --gw` / `creating ... on hv102 failed (address ...
released)`. Found in the Part 2 laptop pull rehearsal, when the replacement container host went
to hv102 (`evidence/router/prev-run-wsl(archived)/archive/05a-laptop-pull-first-try.txt`).

1. After starting a spoke that was off, and after a laptop rejoins: `./cluster.sh update spokes`.
2. Check with a small test guest on it:
   `./cluster.sh hubctl vm add <tenant> test-hvNNN --node hvNNN --mem 256 --image alpine`, then
   `hubctl vm del test-hvNNN`.
3. `update` also restarts the cloud API. Check `./cluster.sh cloud status` shows
   `queue   Redis on state/cloud/redis.sock`. Once it did not: the old Redis removed the socket
   file of the new one while it shut down, and every job failed with `job queue (Redis) is not
   reachable`. Fix: `./cluster.sh cloud stop`, then `./cluster.sh cloud start`.
   A delete asked while Redis was down leaves the VM `deleting` for good, and the tenant's
   `DELETE` answers `already being deleted`; the host still counts against `--max-hosts`. The
   provider clears it: `DELETE /provider/vms/<name>` (admin), then the tenant deletes the host in
   the add-on again.
4. A container host whose VM failed stays in the add-on as `error` and still counts against
   `--max-hosts`: delete it (`DELETE /addon/containers/hosts/{name}`; the PaaS does this by itself
   for empty ones).

## Before a demo or load test

- `./cluster.sh hubctl nodes`: every laptop's spokes `Ready`.
- `./cluster.sh hubctl place --mem 1024 --tenant <paas tenant> --explain`: a new container host
  fits, and on which laptop.
- `provider/capacity/orphans.sh`: no orphans.
- `./cluster.sh update spokes` once every spoke is up (none left with old lab scripts).
- `scale-down.sh`: no `LOST` or `error` hosts.

## Guests on a spoke ping, but downloads stand still

Found on 2026-12-18 on Ubuntu 26.04 (QEMU 10.2.1, kernel 7.0): a container host on hv101 hung at
"installing vdc-host and Docker" for 12 minutes, while the one on the hub took 38 s. `ping` worked,
a download in the guest got 0 KB/s. With UDP tunnel segmentation offload off on the hub's underlay
NIC, the same transfer ran at 12 MB/s and the host finished.

1. Fix: `sudo provider/fix-tunnel-offload.sh` (hub and every Ready spoke; the kit is not changed).
   Only the hub's side was shown to matter; the spokes get it as a precaution.
2. A restarted VM loses the setting. `vdc.sh start` and the test scripts run the fix; after
   `./cluster.sh start hvNNN` by hand, or when a laptop joins or comes back, run it again.
