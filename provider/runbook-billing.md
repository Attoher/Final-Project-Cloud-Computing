# Runbook: metering, billing and the audit log (Role 4)

Role 4 proves **measured service**: every resource a tenant uses is measured, priced, reported,
invoiced, and every request is kept in an audit log that a read-only auditor can check.
Prices are in `provider/service-catalog.md`.

## What measures what

| Meter | What it measures | Runs as | Data |
|---|---|---|---|
| Kit meter (`vdc-cluster/cloud/app/metering.py`) | VM-hours, charged at the flavor's `price_per_hour`, every 5 min while a VM is `running` | inside `./cluster.sh cloud start` | `vdc-cluster/state/cloud/cloud.db` |
| Add-on meter (`vdc-portal/vdc_meter.py`, config `vdc-portal/metrics.json`) | the metrics below | systemd unit `vdc-meter`, started by `vdc.sh start` | `vdc-portal/state/meter.db` |
| Audit log (cloud API) | every API request: who, what, on which target, ok/denied | the cloud API | `cloud.db`, read through `/audit/*` |

`metrics.json`, the enabled metrics:

| Metric | Unit | Price | Source | Why |
|---|---|---:|---|---|
| `vm-hours` | VM-hour | $0 | each running VM | the phase-4 list asks for VM-hours in `vdc_meter.py`; the kit meter already charges them, so this one only counts (and cross-checks the kit meter) |
| `disk` | GB-month | $0.10 | flavor disk of every VM, stopped too | storage is held while stopped |
| `tunnels` | tunnel-hour | $0.01 | open Cloudflare tunnels | |
| `internet` | tenant-hour | $0.002 | tenants with internet on | |
| `container-vcpu` | vCPU-hour | $0.01 | `--cpus` of each running container (`vdc-containers/examples/containers.py cpus`) | container vCPU-hours (phase 4) |
| `container-hours` | container-hour | $0 | each running container (`containers.py count`) | container-hours, one of D4's three levels |
| `node-hours` | VM-hour | $0 | running VMs per tenant and laptop (`provider/billing/node_hours.py`) | data for the contribution ledger (report section 6) |
| `paas-app-hours` | app-hour | $0.005 | running replicas per PaaS app (`provider/billing/paas_meter.py app-hours`) | Part 2: app-hours per PaaS app |
| `paas-requests` | request | $0.00001 | requests counted at each app's router (`paas_meter.py requests`) | Part 2: requests per PaaS app |
| `saas-requests` | request | $0 | requests per SaaS customer, every replica's `/metrics` (`paas_meter.py saas-requests`) | Part 2: usage per SaaS customer |
| `saas-notes` | note-month | $0 | notes per SaaS customer (`paas_meter.py saas-notes`) | Part 2: usage per SaaS customer |

Off: `accounts`, `traffic` (see Optional metrics). The four `paas-*` / `saas-*` metrics are the
Part 2 metering; see "PaaS and SaaS metering" below.

The portal (`--meter-config vdc-portal/metrics.json`) shows the kit's VM-hours and the add-on
metrics together in **Billing → Overview, Reports, Invoices, Pricing**. The $0 lines appear on
invoices too, so a customer sees what was measured. The kit's own API reports (`/provider/usage`,
`/tenant/usage`, `/audit/metering`) show VM-hours only.

No meter back-fills: time while a meter is stopped is not measured.

## Accounts

`vdc.sh start` creates two accounts on its first run, each with a random password kept in
`vdc-portal/state/` (mode 600, not committed). Later starts reuse them.

| Account | Role | Used for | Password file |
|---|---|---|---|
| `meter` | provider | `vdc_meter.py` (only a provider sees every VM) | `vdc-portal/state/meter-password` |
| `auditor` | auditor | reading the audit log and metering, in the portal or `/audit/*`; cannot change anything | `vdc-portal/state/auditor-password` (also shown by `sudo ./vdc.sh status`) |

If `vdc.sh` prints `<user> exists but its password is unknown here`, the account was made by hand:

```sh
sudo vdc-portal/vdc-passwd.sh -k vdc-cluster -r meter     # (or auditor) prints a new password once
echo '<that password>' | sudo tee vdc-portal/state/meter-password >/dev/null
sudo chmod 600 vdc-portal/state/meter-password
sudo ./vdc.sh restart
```

## Start

```sh
sudo ./vdc.sh start      # ... "provider account meter created", "auditor account auditor created", "vdc-meter started"
sudo ./vdc.sh status     # vdc-meter  active; auditor: auditor / <password>
journalctl -u vdc-meter -f
# vdc-meter: API http://127.0.0.1:36100 as meter, every 5 min, metrics: vm-hours, disk, tunnels, ...
# 2026-12-18T09:05:00Z sampled 13 value(s), 0.001611
```

## Check it works (about 15 minutes)

1. As `tenant-a`: one running VM and one running container (Containers → Run a container,
   `nginx:alpine`). Internet access on. Optionally open a tunnel on the VM.
2. One dry round, nothing saved:
   ```sh
   cd vdc-portal && sudo python3 vdc_meter.py --check --user meter --password-file state/meter-password
   ```
   Expect lines for `vm-hours`, `disk`, `node-hours` (each VM), `internet` (tenant),
   `container-vcpu` and `container-hours` (`ctr:<name>`), `tunnels` if one is open. One round is
   value × 5/60 × price (per-month metrics ÷ 730 as well).
3. After two rounds (10 min): **Billing → Overview** as `tenant-a` shows the add-on lines next to
   the VM-hours. Log in as `auditor`: **Audit log** lists tenant-a's requests.
4. `sudo provider/billing/collect-evidence.sh tenant-a` writes `evidence/billing/01`–`11`.
5. As `tenant-a`, **Billing → Invoices** → print the current month to PDF →
   `evidence/billing/12-invoice-tenant-a.pdf`.

## The evidence files

| File | Shows |
|---|---|
| `01-meter-running.txt` | `vdc-meter` active, its rounds in the journal |
| `02-meter-check.txt` | `--check`: every metric, per VM / container / tenant |
| `03-vm-hours-all.txt` | kit meter, every tenant |
| `04-tenant-<t>.txt` | kit meter + `vdc_meter.py --report` for one tenant |
| `05-tenant-<t>-total.txt` | the invoice total line by line; VM-hours of both meters side by side (should agree within a round or two) |
| `06-prices.txt` | flavor prices and metric prices |
| `07-audit-events.txt` | the tenant's audit events by action/result, newest 40; denied requests |
| `08-audit-report-<t>.txt` | `/audit/reports/<t>`: quota, usage, VMs, activity, cost |
| `09-audit-metering.txt` | `/audit/metering` as the auditor |
| `10-auditor-read-only.txt` | the auditor gets 200 on `/audit`, 403 on `/provider` reads and writes |
| `11-contribution-ledger.md` | VM-hours hosted per laptop vs used per owner (report section 6) |
| `13-three-levels-<t>.md` | D4: VM-hours, container-hours and app-hours, requests per app and per SaaS customer; whether they add up |
| `12-invoice-<t>.pdf` | the invoice from the portal (by hand) |

## Contribution ledger (report section 6)

Fill in `provider/billing/owners.json` (who owns which node and which tenant; names, no IPs;
nodes from `./cluster.sh hubctl nodes`), then:

```sh
python3 provider/billing/ledger.py --since 2026-12-01      # Markdown tables for the report
```

It sums the `node-hours` metric: VM-hours hosted per node, used per tenant, and per owner
hosted − used. It only covers the time `vdc-meter` ran, so start the meter early.

## PaaS and SaaS metering (Part 2)

`provider/billing/paas_meter.py` is one command with four metrics. It reads the container service
as the `meter` account, so it needs nothing from the PaaS or SaaS owners, only:

- **The PaaS tenant.** Every command in `metrics.json` has `--tenants tenant-a`. If the PaaS runs
  in another tenant, change it in the four lines and `sudo systemctl restart vdc-meter`.
- **App names.** `paasrouter.py` apps are `<app>-1, <app>-2, ...` plus `<app>-router`; `paas.py`
  apps are `<app>, <app>-r2, ...`. Any other container in the PaaS tenant counts as an app of its
  own (e.g. `cloudnotes-db`).
- **Requests** only for apps behind a `paasrouter.py` router: its nginx counter. The counter also
  counts `paasrouter.py autoscale`'s own status calls (one per interval); the meter's are subtracted.
- **SaaS usage** from `GET /metrics` of every replica, added up: the SaaS keeps its counters in each
  replica's memory, so a call through the router would see only one replica. A replica that
  restarts starts again from zero; that is counted correctly, nothing twice.

Amounts (requests) are differences between rounds, kept in `vdc-portal/state/paas_meter.json`.
A `--check` also moves them on, so during a test the next round counts from the `--check`.

Test, on the hub host, with CloudNotes behind a router and two real customers using it:

```sh
export VDC_USER=<paas tenant user> VDC_PASS=...
paas/router/paasrouter.py status cloudnotes                  # router and replicas ok
# two customers sign up and use CloudNotes in a browser (at the url above), one more than the other
cd vdc-portal && sudo python3 vdc_meter.py --check --user meter --password-file state/meter-password | grep -E 'paas|saas'
# after two meter rounds:
python3 provider/billing/three_levels.py --tenant tenant-a    # D4: the three levels, and whether they add up
```

`three_levels.py` checks that app-hours fit in the app's container-hours, that the containers ran
inside VM-hours, and that the SaaS customers' requests are at most the router's requests (the rest
are pages without a login, sign-ups and health checks). `collect-evidence.sh` writes it to
`evidence/billing/13-three-levels-<tenant>.md`.

## Hand check of one invoice line

A `medium` container host running a full hour: kit meter 12 samples × 5 min × $0.020/h =
**$0.020**. Its disk: 10 GB × 1 h / 730 × $0.10 = **$0.00137**. A container with `--cpus 0.5` for an
hour: 0.5 × $0.01 = **$0.005**. Compare with `05-tenant-tenant-a-total.txt`.

## Demo (provider part: "the meter and an invoice")

1. `journalctl -u vdc-meter -n 5`: the meter runs every 5 minutes.
2. Portal as the new tenant: **Billing → Overview** (cost so far, forecast, rate), then
   **Invoices** → the open month, line by line.
3. Portal as `auditor`: **Audit log** filtered on the new tenant: its sign-up, VM and container
   requests; then show that the auditor cannot change anything.

## Changing a price

- Flavor price: portal **Machine types** (provider) or `PUT /provider/flavors/<name>`. Applies to
  the next kit sample.
- Metric price: edit `vdc-portal/metrics.json`, then `sudo systemctl restart vdc-meter vdc-portal`.
  Each sample keeps the price it was charged at, so past charges do not change.
- Update `provider/service-catalog.md` and add a line to `provider/team-log.md`.

## Optional metrics (off)

| Metric | Turn on | Note |
|---|---|---|
| `traffic` (GB, $0.05) | `"enabled": true` in `metrics.json` | needs root and SSH to the hub; `examples/traffic.sh ../vdc-cluster`; the first round only records counters |
| `accounts` ($1 / account-month) | `"enabled": true` | example of a custom metric from the API |

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `vdc-meter NOT started` | the API did not answer or there is no admin password: `./cluster.sh cloud status`, then `vdc.sh restart` |
| `metric container-vcpu: command exited 1` (or `container-hours`) in the journal | `vdc-containers` is not running (`systemctl status vdc-containers`); the other metrics are still metered |
| Billing shows no add-on lines | portal started without `--meter-config` (old `vdc.sh`), or no round yet (wait 5 min) |
| `ledger: no node-hours samples` | `vdc-meter` has not run in that period |
| `API not reachable` lines | Redis/API down after `update`: `./cluster.sh cloud stop && ./cluster.sh cloud start` (team log 2026-12-10) |
| Gap in charges | the meter or the cluster was stopped; there is no back-fill, which is expected |

## Team log lines to add on the day

| Date | Who | Command | Why |
|---|---|---|---|
| YYYY-MM-DD | (Role 4) | `sudo ./vdc.sh restart` (adds `vdc-meter`, the `meter` and `auditor` accounts, portal `--meter-config`) | Turn on the add-on meter. Evidence: `evidence/billing/01` |
| YYYY-MM-DD | (Role 4) | `provider/billing/collect-evidence.sh tenant-a` | Metering, billing and audit evidence. Evidence: `evidence/billing/02`–`12` |
