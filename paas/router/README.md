# PaaS router and scaling

Owner: Ath Thahir Muhammad Isa Rahmatullah (Part 2: PaaS router and scaling). Code: `paasrouter.py` (router, scaling, heal, rolling
update), `loadgen.py` (load test), `graph.py` (the scaling graph for D4).

Every app is a set of containers on the vdc-containers service, in the PaaS tenant:

| Container | What it is |
|---|---|
| `<app>-1`, `<app>-2`, ... | the replicas, `expose: internal` (reachable only inside the tenant) |
| `<app>-router` | nginx in front of the replicas, with one fixed campus port: the app's URL |

The tool talks only to the container service (`/addon/containers`) and the cloud API (`/tenant/...`)
with a tenant login, as rule 2 asks, and to its own routers over HTTP. No ssh, docker or hubctl.

## Use

On the hub host (the replicas' internal addresses are reachable from there), as a tenant user.
For the documented deployment flow, the repository CLI delegates to this router lifecycle:

```sh
export VDC_USER=<paas tenant user> VDC_PASS=...
export VDC_API_URL=http://127.0.0.1:36100
export VDC_CAAS_URL=http://127.0.0.1:8091

python3 paas/paas.py deploy demo traefik/whoami:v1.10.1 --port 80 --replicas 2 \
  --campus-port 47100 --allow-new-hosts
python3 paas/paas.py status demo       # URL, router, replicas, placement group and host per replica
python3 paas/paas.py scale demo 4 --allow-new-hosts
python3 paas/paas.py logs demo
python3 paas/paas.py delete demo --yes
```

`deploy` and `ensure` create or reconcile both `<app>-1`, `<app>-2`, ... and `<app>-router`,
then print the URL returned by the campus-port API. The URL is preserved on subsequent ensures.
Pass `--campus-port` to require a known fixed port. New host creation is opt-in via
`--allow-new-hosts`; give it to `autoscale` too, or it stops at the room of the hosts that exist.
How replicas are spread: see [Placement of replicas](#placement-of-replicas).

The router also has its operational commands for scaling tests, healing and autoscaling:

```sh
P=paas/router/paasrouter.py
$P rate demo
$P rollout demo traefik/whoami:v1.10.1
$P heal demo
$P autoscale demo --min 2 --max 10 --target 20 --allow-new-hosts --csv evidence/router/03-autoscale.csv
```

Load test and graph:

```sh
python3 paas/router/loadgen.py http://<campus url>/ --phases 60:15,60:70,150:150,60:70,30:10 --csv load.csv
python3 paas/router/graph.py autoscale.csv load.csv -o scaling.svg
```

The tests behind the evidence are in `paas/router/tests/`, one script per evidence file (see
[Evidence](#evidence)). Run them again on the team cluster before the demo.

## How the router works

- nginx (`nginx:alpine`, 64 MB, 1 vCPU) with `upstream app { include upstreams.conf; }`. Requests
  go round robin; a replica that fails is skipped for 10 s and the request is retried on another
  (`proxy_next_upstream error timeout http_502 http_503`, up to 3 tries). Every answer carries
  `X-Upstream`, the replica that served it.
- The upstream list changes with an HTTP `PUT /__router/upstreams.conf`; a loop in the container
  runs `nginx -t` and reloads within a second, and puts the last good list back if the new one is
  invalid. The request counter is `GET /__router/status` (nginx `stub_status`). Both need the
  header `X-Router-Key`, a random key kept in the router container's env; without it: 403
  (`evidence/router/01-create-and-route.txt`).
- The campus port is fixed (`POST /tenant/ports` with `campus_port`), so a router recreated on
  another host keeps the same URL. The campus URL works from other devices on the campus network, not
  from the hub PC itself (the kit forwards only what comes in from outside); there, use the router's
  own address from `status`.

## CLI naming boundary

The supported `paas.py` deploy flow now uses this router's contract: replicas are named
`<app>-1`, `<app>-2`, ... and the router is `<app>-router`. Do not use any legacy/unrouted
container workflow to manage those same names.

Why HTTP and not the add-on's `exec`: in vdc-host, `exec` only accepts a one-word command (its
argument check, `need $# 3`, compares the wrong way round, so `exec NAME nginx -s reload` fails
with `vdc-host: 3`), and it goes over SSH, which timed out on a busy host. The kit is not ours to
change, so the router takes its updates over HTTP instead.

## Placement of replicas

Spread first, then share. A new replica goes to a container host without another replica of the
app's placement group, on a new host if the tenant may have one more (`--max-hosts`, quota). When
there is no such host, it shares one that has room. So two replicas survive the loss of a laptop,
and the app can still grow past the number of hosts. `status` shows the group of each replica that
has a host of its own. When scaling down, replicas that share a host go first.

`heal` may always create a host, since it replaces one that was lost.

## Scaling rule

Every `--interval` (10 s) the autoscaler reads the router's request counter twice and computes
the rate. Target tracking:

    wanted = clamp(ceil(rate / target), min, max)          target = 20 requests/s per replica

- **Up** at once to `wanted` (all new replicas are created in parallel).
- **Down** one replica per round, only after `--down-after` rounds in a row wanted fewer, so a
  short dip does not remove capacity. The replica leaves the router first, then is deleted, so no
  request goes to it.
- **Container hosts follow** through the container service: a replica that fits on no host makes
  the add-on create one (about 80 s); after scaling down, empty hosts are deleted by Part 1's
  scale-down procedure, keeping `--keep-hosts` warm.
- **Heal**: each round also checks that the router and every replica answer. After two failed
  rounds it runs `heal`.

Result (`evidence/router/03-*`, graph `03-autoscale-graph.svg`): a stepped load 15 → 70 → 150 → 70 → 10 req/s.
Replicas went 1 → 4 → 5 → 8. The first step up also brought a second container host, since replicas
spread first; the new replicas took requests 69 s after the decision, when that host was ready. The
next steps shared the two hosts and took 4 s each. When the load fell, replicas went down one by one
to 1 and the empty host was deleted: hosts 1 → 2 → 1. All 32 100 requests were answered:

| Offered | Errors (2026-12-20, Ubuntu, keep-alive) | Errors (2026-12-10, WSL, a new connection per request) |
|---|---|---|
| 10–15 req/s | 0 % | 0 % |
| 70 req/s | 0 % | 1.5 % |
| 150 req/s | 0 % | 9.5 % |

What limited us (for the report's Elasticity section):

- **A new container host takes over a minute** (70 s on Ubuntu, about 80 s under WSL). Until it is
  ready, the replicas there are get more than their share: one replica took 70 req/s for 69 s here. Keeping one warm host
  (`--keep-hosts 1`) or adding one before the load test removes that wait.
- **The connection table of a container host**, for clients without keep-alive: see "Limits we
  know".
- **One laptop.** On the practice cluster the hub, the spokes and the load generator share one
  PC. Under WSL the router briefly stopped answering while the new host VM booted; on native Ubuntu
  it did not. On the team cluster the hosts sit on other laptops.
- **`--max-hosts 2` and the tenant quota** cap the PaaS tenant at two container hosts (Part 1's
  runbook): 9–10 small replicas with the router and the other apps.

## Rolling update

`rollout APP IMAGE` starts one extra replica with the new image and waits until it answers. If it
does not within 90 s (bad image, crash), the rollout deletes it, keeps the old ones and exits
non-zero, so the deploy pipeline can roll back. Then it replaces the replicas one at a time: take an
old one out of the router, delete it, start a new one in its place, wait until it answers, put it
behind the router. The extra one goes last. The app never has fewer answering replicas than before,
and needs room for one more replica, not one more container host.

This is the interface for the PaaS deploy owners: `deploy <app> <image>` on an existing app calls
`rollout`; `scale` and `sync` keep the router in step after any other change. Replica names
`<app>-N` and the router name `<app>-router` are the contract between the two parts.

Result (`evidence/router/04-rolling-update.txt`), 3 replicas under 30 req/s for 200 s:

- to `traefik/whoami:v1.10.1`: 3 replicas replaced in 42 s;
- to `traefik/whoami:no-such-tag`: the first new replica failed, the rollout stopped (exit 1),
  the 3 old replicas kept serving;
- requests during both: **6000 ok, 0 errors**.

## Moving an app off a lost host (the laptop pull)

A container is lost when its host VM is not `running` (cloud API, `GET /tenant/vms?state=true`)
or its port takes no TCP connection, checked twice 3 s apart, so a slow but alive host is not
taken for a lost one. `heal`:

1. deletes the lost containers through the add-on (it drops them without reaching the host);
2. deletes the lost host once it is empty: it still counts against `--max-hosts`, and the
   replacements may need a new host;
3. recreates the router if it was lost, on the same campus port (same URL), with the live
   replicas behind it;
4. creates as many new replicas as were lost (the add-on places them; a new host if needed, on a
   Ready spoke) and puts them behind the router.

Meanwhile the router itself already skips the lost replicas (failed connections are retried on
another replica), so the app keeps answering from the replicas that are left. While something
does not answer, the autoscaler does not scale (it waits for the heal), since the container
service still lists the lost host as ready and could put new replicas there. Before adding
replicas, empty hosts in state `error` (a host whose VM could not be created) are deleted: they
count against `--max-hosts` and would block every later new host.

Result (`evidence/router/05-laptop-pull.txt`, 2026-12-20): 9 replicas, 8 on the hub's container host
and 1 on a second host on spoke hv101; load 20 req/s through the router; hv101 powered off.

| After the pull | What happened |
|---|---|
| 0 s | hv101 off; the router skips its replica at once |
| +1 s | first failed health round; the autoscaler holds scaling |
| +16 s | second failed round: heal starts (rechecks 3 s later, so a slow host is not taken for lost) |
| +30 s | heal deletes the lost replica; the lost host follows at +42 s |
| +52 s | a new replica asked; the container service creates a new host, placed by `spread` on hv102 |
| **+115 s** | **all 9 replicas answer again, on hub + hv102** |

Requests during the whole test: **2898 ok, 2 errors (0.07 %)**, both in the first 20 s. Back on, hv101
still has the old `ctr-tenant-a-2`, while the hub has a new one of that name on hv102; the last
steps of the test find and remove the old one.

The first attempt (`evidence/router/prev-run-wsl(archived)/archive/05a-laptop-pull-first-try.txt`) did not recover: the app kept answering
(0.05 % errors), but the new host failed on hv102, which had missed a kit update while it was off
(`lab-guest add: unknown option --gw`), and the failed host then blocked `--max-hosts`. Both are
fixed: the PaaS now deletes such hosts, and Part 1's runbook has "A spoke that was off during an
update".

When the laptop comes back, run Part 1's `provider/capacity/orphans.sh --apply`
(`provider/runbook-capacity.md`).

## Limits we know

- **Off the hub host the health check is weaker.** The tenant's internal addresses can't be reached from a
  campus PC or the pipeline's runner. With `VDC_ROUTER_VIA=campus` a replica counts as healthy when Docker
  has shown it `running` for a few checks; an app that runs but does not answer is only found by the
  pipeline's smoke test. Run the autoscaler on the hub host, where it checks the port itself.
- **Replicas that share a host are not balanced.** The container service puts them on the fullest
  host that fits. With `--max-hosts 2` and other containers in the tenant, check `status`.
- **Placement evidence stops at tenant-visible VMs.** The CaaS API refuses to co-locate replicas of
  one placement group. New container-host VMs
  require the Cloud API's active `spread` plugin and the create job must confirm that result.
  The tenant APIs expose distinct container-host VM names and scheduler results, not the physical
  laptop/node identity. Verify the VM spread in the demo; physical laptop placement needs
  provider-side evidence if the placement plugin's guarantee is not sufficient.
- The hub host is never pulled, and the router of our demo app ran on the hub's container host.
  If the router's host is lost, `heal` recreates it on the same campus port; the URL is down
  until then (about one heal round plus the time to start nginx, longer if a new host is needed).
- **A container host tracks 8192 connections** (`nf_conntrack_max` of the 1 GB VM), each for about
  2 minutes after it closed. Clients that open a new connection per request fill that table above
  some 68 requests/s, and the host then drops new connections for all its containers. Found on
  2026-12-18: `ab` without keep-alive left the router and both replicas not answering for a
  while (`nf_conntrack: table full, dropping packet` in the host's `dmesg`). `loadgen.py` now keeps its
  connections open, as browsers do (`--no-keepalive` for the old way). The errors at 70 and 150
  req/s in the WSL run, which used a new connection per request, probably had the same cause.
  The limit belongs to the VM, not to our router; a container host with more RAM gets a bigger table.
- **A container deleted while its host does not answer may still run there.** The container service
  then says "did not answer; the container goes with the host" and forgets it. If the host was
  only busy, the old container keeps its name and port, and the next replica of that name fails
  with `Run 'docker run --help'`. Seen on 2026-12-18 after the full connection table above. The PaaS
  deletes a replica that failed to start, and that removed the leftover too: scale again.
- The autoscaler is one process on the hub host. If it stops, the app keeps running at its
  current size, without scaling or healing.

## Evidence

Every script writes the files of the same name (run as root on the hub host), for example
`sudo paas/router/tests/03-autoscale.sh`.

| Script (`paas/router/tests/`) | Evidence (`evidence/router/`) | Shows |
|---|---|---|
| `01-create-and-route.sh` | `01-create-and-route.txt` | app created; requests alternate between replicas; control path refuses without the key |
| `02-rate-and-scale.sh` | `02-rate-and-scale.txt` | rate measured at the router under `ab`; scale 2 → 4 → 2 with no failed request |
| `03-autoscale.sh` | `03-autoscale.txt`, `-log.txt`, `-load-log.txt` | the autoscaler under the stepped load: errors per load level, every decision |
| | `03-autoscale.csv`, `-load.csv` | the data: rate, replicas, hosts (per round); offered, ok, errors, latency (per second) |
| | `03-autoscale-graph.svg` | **the D4 graph**: scale up and down, with container hosts |
| `04-rolling-update.sh` | `04-rolling-update.txt`, `-load.csv` | rolling update under load; a bad image stopped with the old replicas kept |
| `05-laptop-pull.sh` | `05-laptop-pull.txt`, `-autoscaler-log.txt`, `-autoscale.csv`, `-load.csv` | a spoke powered off with replicas on it, under load: detection, heal, recovery |

The runs on the WSL practice cluster are in `evidence/router/prev-run-wsl(archived)/`.

Taken on the single-laptop practice cluster (Ubuntu 26.04). Internal and campus addresses in these files
must be redacted before the report (rule 6).
