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

On the hub host (the replicas' internal addresses are reachable from there), as a tenant user:

```sh
export VDC_USER=<paas tenant user> VDC_PASS=...        # VDC_URL defaults to http://127.0.0.1:8080
P=paas/router/paasrouter.py

$P create demo traefik/whoami --port 80 --replicas 2 --campus-port 47100
$P status demo            # URL, router, replicas, which host each runs on, whether each answers
$P scale demo 4
$P rate demo              # requests/s measured at the router
$P rollout demo traefik/whoami:v1.10.1          # rolling update, one replica at a time
$P heal demo              # replace the router / replicas whose host is lost
$P autoscale demo --min 1 --max 10 --target 20 --csv evidence/router/autoscale.csv
$P delete demo
```

Load test and graph:

```sh
python3 paas/router/loadgen.py http://<campus url>/ --phases 60:15,60:70,150:150,60:70,30:10 --csv load.csv
python3 paas/router/graph.py autoscale.csv load.csv -o scaling.svg
```

The tests behind the evidence, to run again on the team cluster before the demo (each one's
header lists its settings):

```sh
paas/router/test-autoscale.sh demo                           # D4: 03-*, autoscale.csv, load.csv, scaling.svg
paas/router/test-rollout.sh demo traefik/whoami:v1.10.1      # 04-rolling-update.txt
paas/router/test-laptop-pull.sh demo 9                       # 05-laptop-pull.txt (powers a spoke off)
```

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
  another host keeps the same URL.

Why HTTP and not the add-on's `exec`: in vdc-host, `exec` only accepts a one-word command (its
argument check, `need $# 3`, compares the wrong way round, so `exec NAME nginx -s reload` fails
with `vdc-host: 3`), and it goes over SSH, which timed out on a busy host. The kit is not ours to
change, so the router takes its updates over HTTP instead.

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

Result (`evidence/router/03-*`, `scaling.svg`): a stepped load 15 → 70 → 150 → 70 → 10 req/s.
Replicas went 1 → 2 → 4 → 5 → 8 → 9; at 8 the first host was full and a second container host
came, placed by `spread` on the other spoke. After the load stopped, replicas went down one by one
to 1 and the empty host was deleted.

| Offered | Errors |
|---|---|
| 10–15 req/s | 0 % |
| 70 req/s | 1.5 % |
| 150 req/s | 9.5 % |

What limited us (for the report's Elasticity section):

- **A new container host takes about 80 s.** The step to 150 req/s needed one; until it was ready
  the 5 replicas got more than their share, and errors came. Keeping one warm host
  (`--keep-hosts 1`) or adding one before the load test removes that wait.
- **One laptop.** On the practice cluster the hub, the spokes and the load generator share one
  PC (WSL, 16 GB with Windows). The new host VM booting took CPU and RAM from the hub, and the
  router briefly stopped answering. On the team cluster the hosts sit on other laptops.
- **`--max-hosts 2` and the tenant quota** cap the PaaS tenant at two container hosts (Part 1's
  runbook): 9–10 small replicas with the router and the other apps.

## Rolling update

`rollout APP IMAGE` replaces the replicas one at a time: start one new replica with the new
image, wait until it answers, put it behind the router, take one old replica out of the router,
delete it, repeat. The app never has fewer answering replicas than before. If a new replica does
not answer within 90 s (bad image, crash), it stops, deletes the new one, keeps the old ones and
exits non-zero, so the deploy pipeline can roll back.

This is the interface for the PaaS deploy owners: `deploy <app> <image>` on an existing app calls
`rollout`; `scale` and `sync` keep the router in step after any other change. Replica names
`<app>-N` and the router name `<app>-router` are the contract between the two parts.

Result (`evidence/router/04-rolling-update.txt`), 3 replicas under 30 req/s for 200 s:

- to `traefik/whoami:v1.10.1`: 3 replicas replaced in 30 s;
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

Result (`evidence/router/05-laptop-pull.txt`): 9 replicas, 7 on the hub's container host and 2 on
a second host on spoke hv101; load 20 req/s through the router; hv101 powered off.

| After the pull | What happened |
|---|---|
| 0 s | hv101 off; the router skips its 2 replicas at once |
| +16 s | first failed health round; the autoscaler holds scaling |
| +25 s | second failed round: heal starts (rechecks 3 s later, so a slow host is not taken for lost) |
| +40 s | heal deletes the 2 lost replicas, then the lost host |
| +54 s | 2 new replicas asked; the container service creates a new host, placed by `spread` on hv102 |
| **+175 s** | **all 9 replicas answer again, on hub + hv102** |

Requests during the whole test: **8395 ok, 5 errors (0.06 %)**, all in the first 60 s.

The first attempt (`05a-laptop-pull-first-try.txt`) did not recover: the app kept answering
(0.05 % errors), but the new host failed on hv102, which had missed a kit update while it was off
(`lab-guest add: unknown option --gw`), and the failed host then blocked `--max-hosts`. Both are
fixed: the PaaS now deletes such hosts, and Part 1's runbook has "A spoke that was off during an
update".

When the laptop comes back, run Part 1's `provider/capacity/orphans.sh --apply`
(`provider/runbook-capacity.md`).

## Limits we know

- **Replicas are not spread over hosts by the PaaS.** The container service has no way to choose
  a host: it puts each container on the fullest host that still fits (`pick_host` in
  vdc-containers, to save VM-hours). So replicas gather on one host until it is full, and only
  then go to a second host, which `spread` puts on another laptop. Phase 6.3 asks for replicas
  over different hosts and laptops. Options, for the team and the container service owner: an
  optional `host` (or anti-affinity) field in the add-on; or replicas sized so that few fit on one
  host. Until then, `heal` covers the loss of a host.
- The hub host is never pulled, and the router of our demo app ran on the hub's container host.
  If the router's host is lost, `heal` recreates it on the same campus port; the URL is down
  until then (about one heal round plus the time to start nginx, longer if a new host is needed).
- The autoscaler is one process on the hub host. If it stops, the app keeps running at its
  current size, without scaling or healing.

## Evidence

| File | Shows |
|---|---|
| `evidence/router/01-create-and-route.txt` | app created; requests alternate between replicas; control path refuses without the key |
| `evidence/router/02-rate-and-scale.txt` | rate measured at the router under `ab`; scale 2 → 4 → 2 with no failed request |
| `evidence/router/03-autoscale-log.txt`, `03-autoscale-summary.txt` | the autoscaler under the stepped load: every decision, errors per load level |
| `evidence/router/autoscale.csv`, `load.csv` | the data: rate, replicas, hosts (per round); offered, ok, errors, latency (per second) |
| `evidence/router/scaling.svg` | **the D4 graph**: scale up and down, with container hosts |
| `evidence/router/04-rolling-update.txt` | rolling update under load; a bad image stopped with the old replicas kept |
| `evidence/router/05-laptop-pull.txt`, `05-pull-autoscaler-log.txt`, `pull-load.csv` | a spoke powered off with replicas on it, under load: detection, heal, recovery in 175 s |
| `evidence/router/05a-*` | the first attempt, which found the stale spoke and the blocking `error` host |

Taken on the single-laptop practice cluster (WSL). Internal and campus addresses in these files
must be redacted before the report (rule 6).
