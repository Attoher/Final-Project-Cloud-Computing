# Service Catalog — VDC Cloud Provider

This catalog defines the services, machine sizes (*flavors*), prices, images, and tenant limits of our Virtual Data Center (`vdc-cluster`), plus a short self-service guide for new customers.

---

## 1. What We Sell

| Service | Layer | Target Use | Self-Service Entry Point |
|---|---|---|---|
| **Virtual Machines** | IaaS | Workloads needing a full Linux OS and SSH access | Portal: **Compute → VM instances** (or Cloud API `/tenant/vms`) |
| **Managed Containers** | CaaS | Running Docker containers or Compose stacks directly without manually managing a VM | Portal: **Containers → Run a container** (or `/addon/containers`) |
| **App Hosting & CI/CD** | PaaS | Deploying stateless web apps with routing, scaling, and rolling updates | PaaS CLI (`deploy`, `scale`, `logs`, `env`, `delete`, `list`) + campus router URL |

---

## 2. Flavors, Pricing, and Rationale (*Why*)

### Compute Flavors (VM-hours)

| Flavor | vCPU | RAM | Disk | Price / Hour | Price / Month (730 h) | Rationale (*Why*) |
|---|---:|---:|---:|---:|---:|---|
| `tiny` | 1 | 256 MB | 2 GB | `$0.005` | `$3.65` | Entry tier for lightweight tests, jump hosts, or minimal background utilities. |
| `small` | 1 | 512 MB | 5 GB | `$0.010` | `$7.30` | **2× RAM** and **2.5× disk** over `tiny` for light web/API VMs; priced at **2×** `tiny`. |
| `medium` | 2 | 1024 MB | 10 GB | `$0.020` | `$14.60` | **2× vCPU, RAM, and disk** over `small` (**2×** price). Used by default for **managed container hosts** (`ctr-<tenant>-N`), reserving `256 MB` for the host OS and leaving **`768 MB` usable** for containers. |

### Metered Platform Charges

| Resource | Unit | Price | Billing Note |
|---|---|---:|---|
| **VM compute** | VM-hour | `$0.005`–`$0.020` | Active in the Cloud API meter (`VM-hours`, sampled every 5 minutes while a VM is `running`). Container hosts (`medium`) are billed as tenant VMs; containers inside share that host. |
| **Allocated disk** | GB-month | `$0.10` | Configured in `vdc_meter.py` (`metrics.json`); charged on each VM's flavor disk, including while stopped. |
| **Public tunnels** | tunnel-hour | `$0.01` | Configured in `vdc_meter.py` (`metrics.json`); charged for each open Cloudflare quick tunnel attached to a VM. |
| **Internet access** | tenant-hour | `$0.002` | Configured in `vdc_meter.py` (`metrics.json`); charged while tenant internet access is enabled (required so container hosts can pull registry images). |
| **Container vCPU** | vCPU-hour | `$0.01` | Configured in `vdc_meter.py` (`metrics.json`, metric `container-vcpu`); charged for the `--cpus` reserved by each running container (`vdc-containers/examples/containers.py`), on top of the host VM's hours. |

### PaaS and SaaS metering (Part 2)

| Resource | Unit | Price | Billing Note |
|---|---|---:|---|
| **PaaS app** | app-hour | `$0.005` | Platform fee per running replica of an app (`paasrouter.py` or `paas.py`), on top of the containers' own charges; routers are not counted. Metric `paas-app-hours`. |
| **PaaS requests** | request | `$0.00001` (`$0.01` per 1,000) | HTTP requests counted at each app's router. Metric `paas-requests`. |
| **SaaS usage per customer** | request, note-month | `$0` | Requests and stored notes per CloudNotes customer, from each replica's `GET /metrics`: what the SaaS can bill its own customers for. Metrics `saas-requests`, `saas-notes`. |

**Measured but not charged** (price `$0`, shown on invoices for transparency): `vm-hours` (a second, independent count of VM-hours, to cross-check the kit meter), `container-hours` (running containers), and `node-hours` (VM-hours per laptop, for the contribution ledger). Every API request is also kept in the audit log, readable by the read-only `auditor` account (portal **Audit**, or `/audit/events`).

*(The **VM compute** table appears under **Billing → Pricing**. The additional charges (disk, tunnels, internet, container vCPU-hours) are metered by `vdc_meter.py`, which `vdc.sh start` runs as the `vdc-meter` service; see `provider/runbook-billing.md`.)*

---

## 3. Available Images

| Type | Image Name | Default Login User | Notes |
|---|---|---|---|
| **VM Base Image** | `alpine` | `alpine` | Primary lightweight cloud-init image (also used as the container host base image). |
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
