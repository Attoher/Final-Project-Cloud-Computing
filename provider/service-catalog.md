# Service Catalog — VDC Cloud Provider

This catalog defines the services, machine sizes (*flavors*), prices, images, and tenant limits of our Virtual Data Center (`vdc-cluster`), plus a short self-service guide for new customers.

---

## 1. What We Sell

| Service | Layer | Target Use | Self-Service Entry Point |
|---|---|---|---|
| **Virtual Machines** | IaaS | Workloads needing a full Linux OS and SSH access | Portal: **Compute → VM instances** (or Cloud API `/tenant/vms`) |
| **Managed Containers** | CaaS | Running Docker containers or Compose stacks directly without manually managing a VM | Portal: **Containers → Run a container** (or `/addon/containers`) |
| **App Hosting & CI/CD** | PaaS | Deploying stateless web apps with routing, scaling, and rolling updates | PaaS CLI (`deploy`, `scale`, `logs`, `env`, `delete`, `list`) + campus router URL |
| **Networking add-ons** | IaaS | Reaching a guest from campus or the internet | Portal: **VM instances → Ports / Tunnels / Floating IPs** (campus ports, quick tunnels, floating IPs) |
| **CloudNotes** | SaaS | A ready-to-use notes app: end customers sign up in a browser and keep private notes | Browser: the CloudNotes campus URL (**Sign up**, then **Notes**) |

### Accounts and Roles

| Role | Who | Can do |
|---|---|---|
| `consumer` | a tenant user (one tenant each) | create, use and delete its own VMs, containers, apps; see its own usage and invoices |
| `provider` | the cloud operator (`admin`; the `meter` service account) | everything: tenants, quotas, flavors, prices, every tenant's usage |
| `auditor` | an independent reviewer | **read only**: audit log, tenant reports, metering; every write is refused (HTTP 403) |

CloudNotes customers are **not** tenants of the cloud: they have an account in the CloudNotes app only, and the tenant that runs CloudNotes pays for the infrastructure (see §2).

---

## 2. Flavors, Pricing, and Rationale (*Why*)

### Pricing Principles

1. **The kit's flavor prices are the anchor.** `tiny`/`small`/`medium` keep the prices built into the Cloud API; every other price is set on the same scale so the bill reads consistently.
2. **Pay for what is used or reserved.** Every price is tied to a resource that is consumed or held for the tenant (vCPU, disk, tunnel, internet path), charged only while it exists.
3. **Charge each use once.** When two metrics measure the same thing, only one carries a price; the other is `$0` and used for cross-checks and reports.
4. **Small numbers, sensible ratios.** A demo lasts minutes, so prices are small enough to read as real money on a laptop cluster, while the ratios between them (2× resources = 2× price) stay meaningful.

### Compute Flavors (VM-hours)

| Flavor | vCPU | RAM | Disk | Price / Hour | Price / Month (730 h) | Rationale (*Why*) |
|---|---:|---:|---:|---:|---:|---|
| `tiny` | 1 | 256 MB | 2 GB | `$0.005` | `$3.65` | Entry tier for lightweight tests, jump hosts, or minimal background utilities. Its price is the **base unit** of the whole catalog: the cheapest thing a tenant can run, and the reference for the other prices (a PaaS replica-hour costs the same). |
| `small` | 1 | 512 MB | 5 GB | `$0.010` | `$7.30` | **2× RAM** and **2.5× disk** over `tiny` for light web/API VMs; priced at **2×** `tiny`. RAM is the scarcest resource on a laptop cluster, so the price follows RAM; the extra disk is not charged here but by the separate disk charge. |
| `medium` | 2 | 1024 MB | 10 GB | `$0.020` | `$14.60` | **2× vCPU, RAM, and disk** over `small` (**2×** price). Used by default for **managed container hosts** (`ctr-<tenant>-N`), reserving `256 MB` for the host OS and leaving **`768 MB` usable** for containers. `$0.01` per vCPU here sets the container vCPU price. |

Prices are **linear** (twice the resources, twice the price), so a tenant pays the same per unit on any size and never has a reason to pick a flavor just for its price.

### Metered Platform Charges

| Resource | Unit | Price | Billing Note | Rationale (*Why*) |
|---|---|---:|---|---|
| **VM compute** | VM-hour | by flavor: `$0.005` (tiny), `$0.010` (small), `$0.020` (medium) | Active in the Cloud API meter (`VM-hours`, sampled every 5 minutes while a VM is `running`). Container hosts (`medium`) are billed as tenant VMs; containers inside share that host. | A running VM holds vCPU and RAM on a laptop; a stopped VM frees them, so only `running` time is charged. |
| **Allocated disk** | GB-month | `$0.10` | Configured in `vdc_meter.py` (`metrics.json`); charged on each VM's flavor disk, including while stopped. | Disk occupies laptop storage even while the VM is stopped, so it is charged while it exists. Per month because storage is long-lived; close to public-cloud block-storage prices (about `$0.08`–`$0.10` per GB-month). |
| **Public tunnels** | tunnel-hour | `$0.01` | Configured in `vdc_meter.py` (`metrics.json`); charged for each open Cloudflare quick tunnel attached to a VM. | Exposes a guest to the internet and uses hub resources. Half a `medium` hour: no dedicated CPU or RAM, but enough that idle tunnels get closed. |
| **Internet access** | tenant-hour | `$0.002` | Configured in `vdc_meter.py` (`metrics.json`); charged while tenant internet access is enabled (required so container hosts can pull registry images). | Shares the campus uplink. Almost every tenant needs it, so it is kept very cheap, and charged per hour switched on rather than per GB (traffic per GB is not metered, so it is not billed twice). |
| **Container vCPU** | vCPU-hour | `$0.01` | Configured in `vdc_meter.py` (`metrics.json`, metric `container-vcpu`); charged for the `--cpus` reserved by each running container (`vdc-containers/examples/containers.py`), on top of the host VM's hours. | Equal to one vCPU of `medium` (`$0.02 / 2`), so a vCPU costs the same in a container as in a VM. The reserved `--cpus` is charged because that capacity is held for the tenant; a container can reserve a fraction (e.g. `0.5`), which is where it saves money. |

### PaaS and SaaS metering (Part 2)

| Resource | Unit | Price | Billing Note | Rationale (*Why*) |
|---|---|---:|---|---|
| **PaaS app** | app-hour | `$0.005` | Platform fee per running replica of an app (`paasrouter.py` or `paas.py`), on top of the containers' own charges; routers are not counted. Metric `paas-app-hours`. | Pays for what the platform does for the app (router, health checks, scaling, healing). The same as `tiny`: a replica is a small managed service. Routers are platform overhead, so the tenant pays only for its replicas. |
| **PaaS requests** | request | `$0.00001` (`$0.01` per 1,000) | HTTP requests counted at each app's router. Metric `paas-requests`. | More traffic means more router work: quiet apps cost almost nothing, busy apps pay for their load. 1,000 requests cost the same as one tunnel-hour. |
| **SaaS usage per customer** | request, note-month | `$0` | Requests and stored notes per CloudNotes customer, from each replica's `GET /metrics`: what the SaaS can bill its own customers for. Metrics `saas-requests`, `saas-notes`. | CloudNotes customers are not our tenants, and their requests are already charged to the tenant running CloudNotes as PaaS requests at the router; pricing them again would bill the same request twice. Measured so the SaaS owner can bill its own customers (*showback*). |

**Measured but not charged** (price `$0`, shown on invoices for transparency): `vm-hours` (a second, independent count of VM-hours, to cross-check the kit meter), `container-hours` (running containers; their vCPU is already charged), and `node-hours` (VM-hours per laptop, for the contribution ledger, an internal team matter). Every API request is also kept in the audit log, readable by the read-only `auditor` account (portal **Audit**, or `/audit/events`).

*(The **VM compute** table appears under **Billing → Pricing**. The additional charges (disk, tunnels, internet, container vCPU-hours) are metered by `vdc_meter.py`, which `vdc.sh start` runs as the `vdc-meter` service; see `provider/runbook-billing.md`.)*

### Worked Example (one hour of a PaaS app)

One `medium` container host, one replica reserving `0.5` vCPU, internet on, 1,000 requests:

| Line | Calculation | Cost |
|---|---|---:|
| VM `medium` | 1 h × `$0.02` | `$0.0200` |
| Disk 10 GB | 10 × `$0.10` ÷ 730 h | `$0.0014` |
| Internet | 1 h × `$0.002` | `$0.0020` |
| Container vCPU | 0.5 × `$0.01` | `$0.0050` |
| PaaS app | 1 replica-hour × `$0.005` | `$0.0050` |
| PaaS requests | 1,000 × `$0.00001` | `$0.0100` |
| **Total** | | **≈ `$0.043`** |

The infrastructure (the VM) is the largest line; the PaaS platform fee is roughly half of it, the same shape as a managed container service in a public cloud.

### How Billing Works

- **Sampling:** both meters sample every 5 minutes; a sample is `value × 5/60 h × price` (per-month prices are divided by 730 h).
- **Usage reports:** **Billing → Overview** (month to date and forecast) and **Billing → Reports** (by VM, flavor or tenant, any date range).
- **Invoices:** **Billing → Invoices**, one per tenant per month, line by line; print to PDF.
- **Rounding:** portal totals show 2 decimals, so a few minutes of use can still read `$0.00`; rates and quantities show more digits.
- **Price changes:** apply to new samples only. Each sample keeps the price it was charged at, so past charges never change.
- **Audit:** every API request (who, when, what, result) is in the audit log, readable by the `auditor` account.

---

## 3. Available Images

| Type | Image Name | Default Login User | Notes |
|---|---|---|---|
| **VM Base Image** | `alpine` | `alpine` | Primary lightweight cloud-init image (also used as the container host base image). |
| **VM Test Image** | `cirros` | `cirros` | Built into the kit; tiny image for quick network tests, ignores cloud-init settings. |
| **Container Images** | Public Docker/GHCR images | — | E.g. `nginx:alpine` or `ghcr.io/<org>/<app>:<tag>`, pulled over the tenant's internet access. |

*(Additional VM images such as `ubuntu` appear in the Portal image list only if imported by the provider.)*

---

## 4. Default Tenant Quotas & Limits

New tenants receive the following default limits (request a quota increase from the provider if larger workloads are needed, e.g. for PaaS hosting):

| Resource | Default Limit | Practical Effect |
|---|---:|---|
| `max_vms` | **4** | Total VMs per tenant, including auto-created container hosts (`ctr-<tenant>-N`). |
| `max_vcpus` | **4** | Fits up to **2 `medium` VMs** (`2 × 2 vCPU`). |
| `max_mem_mb` | **2048 MB** | Fits up to **2 `medium` VMs** (`2 × 1024 MB`). |
| `max_disk_gb` | **40 GB** | Total allocated flavor disk across all tenant VMs. |
| `max_ports` | **5** | Campus ports (`TENANT_PORTS`) for external access without a floating IP. |
| `max_hosts` (`vdc-containers`) | **2** | Maximum container host VMs per tenant (`768 MB` container RAM each). |
| `max_ips` / `max_tunnels` / `max_floating_ips` | **2** / **2** / **1** | Extra internal IPs, quick tunnels, and floating IPs. |

**Capacity & Placement Notes:** New VMs and container hosts are placed across Ready cluster nodes using the active `spread` policy (`SCHED_MODE=active`). Launching a tenant's **first container** automatically provisions a `medium` `alpine` container host (~80 seconds before the container starts). Requests exceeding remaining vCPU/RAM quota or `max_hosts=2` are rejected until old resources are removed or the quota is raised.

---

## 5. Customer Self-Service Quickstart

Log in to the Portal using the tenant account provided for you:

1. **Run a Container:** Open **Containers → Run a container**, set **Name** (lowercase letters/digits/dashes), **Image** (e.g. `nginx:alpine`), **Ports** (`80`), select **Who reaches those ports → Campus ports**, and click **Run**. Wait for the entry in **Jobs** to finish and the container status to turn **running**.
2. **Reach It from Campus:** Check the **Reach it** column in **Containers** (format `<lab-pc>:<campus-port>`) and open it in a browser or with `curl http://<lab-pc>:<campus-port>`.
3. **Check Usage & Invoice:** Open **Billing → Overview**, **Billing → Reports**, **Billing → Invoices**, and **Billing → Pricing** to inspect VM-hours, container/platform charges, and current totals.
4. **Deploy an App (PaaS):** with the tenant login in `VDC_USER` / `VDC_PASS`, run
   `python3 paas/paas.py deploy <app> <image> --port <port> --replicas 2 --campus-port <campus-port> --allow-new-hosts`,
   then `python3 paas/paas.py status <app>`. The CLI creates the replicas, the router and the campus URL; see `paas/README.md`.
5. **Clean Up:** delete what you no longer need (**Containers → Delete**, `python3 paas/paas.py delete <app>`, **VM instances → Delete**). Empty container hosts are removed by the provider's scale-down, and billing stops when a resource is gone.

**CloudNotes customers** only need the CloudNotes URL: **Sign up**, log in, and add notes. Each customer sees only their own notes.

---

## 6. Service Levels and What Is Not Covered

This is a teaching cloud on student laptops; we state honestly what it does and does not promise.

| Topic | What we provide | Not covered |
|---|---|---|
| **Availability** | Apps with 2 or more replicas spread across laptops keep answering when one laptop is lost; lost replicas are rebuilt on another laptop (about 2 minutes in our tests). | The **hub** (Cloud API, portal, campus edge) is a single point of failure: if it stops, the cloud stops. |
| **Data** | VM disks stay while the VM exists, including when it is stopped. | **No backups.** A VM or database on a lost laptop is lost with it; keep stateful services on the hub node. |
| **Capacity** | New VMs and hosts go to Ready nodes by the `spread` policy; the provider adds or removes laptops as needed. | Requests beyond the tenant quota or free cluster capacity are refused, not queued. |
| **Network** | Campus ports and floating IPs reach guests from the campus network; quick tunnels reach them from the internet. | Bandwidth is shared and not guaranteed. |
| **Support** | Quota increases and recovery on request from the provider team; changes are recorded in `provider/team-log.md`. | No out-of-hours support. |
