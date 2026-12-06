# Team log

One line per change to the cluster: date, who, command, why.

| Date | Who | Command | Why |
|---|---|---|---|
| 2026-12-06 | Role 5 (Capacity and placement) | `./cluster.sh sched mode active` | Let the `spread` policy place guests instead of only logging its choice (shadow). Phase 6.3 needs replicas and container hosts on different laptops. Evidence: `evidence/placement/02-shadow-before.txt`, `04-active-after.txt` |
| 2026-12-06 | Role 5 | `vdc.sh`: vdc-containers started with `--max-hosts 2` (`VDC_MAX_HOSTS`) | Make the container-host limit explicit; 2 matches the default tenant quota (2048 MB, 4 vCPU = two `medium` hosts) |
| 2026-12-06 | Role 5 | tests with tenant-a: container `big` (600 MB) created and deleted, hosts `ctr-tenant-a-2` created and deleted three times | Scale-up, `--max-hosts` limit and scale-down tests. Evidence: `evidence/capacity/01`–`03` |
| 2026-12-06 | Role 5 | `./cluster.sh stop hv101` / `start hv101` (three times) | Rehearsal of a lost laptop with a container host on it. Evidence: `evidence/capacity/04`–`07` |
| 2026-12-06 | Role 5 | `provider/capacity/orphans.sh --apply` | Removed the orphan domain `ctr-tenant-a-2` that hv101 kept after it came back; without it the next host of that name on hv101 fails |
