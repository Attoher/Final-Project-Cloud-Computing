# Team log

One line per change to the cluster: date, who, command, why.

| Date | Who | Command | Why |
|---|---|---|---|
| 2026-12-06 | Ath Thahir Muhammad Isa Rahmatullah (Role 5, Capacity and placement) | `./cluster.sh sched mode active` | Let the `spread` policy place guests instead of only logging its choice (shadow). Phase 6.3 needs replicas and container hosts on different laptops. Evidence: `evidence/placement/02-shadow-before.txt`, `04-active-after.txt` |
| 2026-12-06 | Ath Thahir Muhammad Isa Rahmatullah | `vdc.sh`: vdc-containers started with `--max-hosts 2` (`VDC_MAX_HOSTS`) | Make the container-host limit explicit; 2 matches the default tenant quota (2048 MB, 4 vCPU = two `medium` hosts) |
| 2026-12-06 | Ath Thahir Muhammad Isa Rahmatullah | tests with tenant-a: container `big` (600 MB) created and deleted, hosts `ctr-tenant-a-2` created and deleted three times | Scale-up, `--max-hosts` limit and scale-down tests. Evidence: `evidence/capacity/01`–`03` |
| 2026-12-06 | Ath Thahir Muhammad Isa Rahmatullah | `./cluster.sh stop hv101` / `start hv101` (three times) | Rehearsal of a lost laptop with a container host on it. Evidence: `evidence/capacity/04`–`07` |
| 2026-12-06 | Ath Thahir Muhammad Isa Rahmatullah | `provider/capacity/orphans.sh --apply` | Removed the orphan domain `ctr-tenant-a-2` that hv101 kept after it came back; without it the next host of that name on hv101 fails |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `POST /tenant/vms/ctr-tenant-a-1/start` (as tenant-a), after each WSL restart | The hub host restarted and its container host came back `shut off`. Runbook: "After the hub host restarts". Evidence: `evidence/capacity/08` |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `paasrouter.py create demo traefik/whoami --port 80 --campus-port 47100` (tenant-a) | Demo app for the router and scaling tests. Evidence: `evidence/router/01`, `02` |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `paasrouter.py autoscale demo --min 1 --max 10 --target 20` with `loadgen.py`, stepped load | Load test for D4: replicas 1 → 9 → 1, a second container host created and deleted. Evidence: `evidence/router/03-*`, `scaling.svg` |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `paasrouter.py rollout demo ...` under load | Rolling update test (good image, then a bad one). Evidence: `evidence/router/04` |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `./cluster.sh start hv102`; `./cluster.sh stop <spoke>` with replicas on it, then `start`, `orphans.sh --apply` | Laptop pull rehearsal under load; hv102 started so the lost replicas had a spoke to go to. Evidence: `evidence/router/05` |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `./cluster.sh hubctl vm add tenant-a dbg-hv102 --node hv102 ...` (then `vm del`); `./cluster.sh update spokes` | The first pull rehearsal failed to place the new host on hv102: hv102 had missed a kit update (`unknown option --gw`). Evidence: `evidence/router/05a` |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `./cluster.sh cloud stop` / `cloud start` | After `update`, the cloud API's Redis socket was gone (`job queue (Redis) is not reachable`) |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `DELETE /provider/vms/ctr-tenant-a-2` (admin), then `DELETE /addon/containers/hosts/ctr-tenant-a-2` (tenant-a) | A VM left `deleting` by a delete asked while Redis was down; it blocked `--max-hosts` |
| 2026-12-10 | Ath Thahir Muhammad Isa Rahmatullah | `orphans.sh --apply` (after hv101 was Ready); `./cluster.sh stop hv102` | Removed the orphan `ctr-tenant-a-2` on hv101; hv102 off again to free RAM on the practice PC |
| 2026-12-18 | Ath Thahir Muhammad Isa Rahmatullah | `provider/capacity/rehearse-lost-laptop.sh hv101` (twice; stops and starts hv101, creates and deletes `big` and `ctr-tenant-a-2`, `orphans.sh --apply`) | Rehearsal of "Recover after a laptop is lost". First run: step 4 failed to pull the image right after hv101 rejoined (now retried), and `ctr-tenant-a-1` was still off after the restart. Second run clean. Evidence: `evidence/capacity/06` |
