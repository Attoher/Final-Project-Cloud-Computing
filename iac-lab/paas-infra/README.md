# PaaS infrastructure module

This module provisions a routed sample app from an existing tenant through the documented PaaS
CLI. It ensures at least two app replicas, the app router and a fixed campus port, then opens the
campus URL from the runner. Replica placement is strict: the CaaS add-on must place each replica
on a distinct container-host VM and the Cloud API must confirm active spread placement. The
playbooks use tenant Cloud/CaaS APIs only; they do not call `hubctl`, Docker or host access.

The default app is `traefik/whoami:v1.10.1`, named `<VDC_PREFIX>paas-smoke`. Its replicas listen
on container port 80, and the router owns the campus URL.

## Required configuration

Provide these values through the environment or repository variables/secrets:

- `VDC_API`: Cloud API base URL.
- `VDC_CONTAINERS`: CaaS add-on base URL.
- `VDC_USER`, `VDC_PASS`: tenant credentials.
- `VDC_PREFIX`: optional unique prefix for the bootstrap container.
- `PAAS_BOOTSTRAP_NAME`: optional full app name override (up to 23 characters).
- `PAAS_BOOTSTRAP_IMAGE`, `PAAS_BOOTSTRAP_PORT`, `PAAS_BOOTSTRAP_MEM_MB`,
  `PAAS_BOOTSTRAP_CPUS`, `PAAS_BOOTSTRAP_REPLICAS`: optional desired app settings; at least two
  replicas are required.
- `PAAS_BOOTSTRAP_CAMPUS_PORT`: required fixed campus port, 1024-65535.
- `PAAS_ALLOW_NEW_HOSTS=true`: explicit approval for creating container-host VMs on an empty
  tenant or when the placement group needs additional hosts. This must be configured for the
  initial empty-tenant apply.

The Cloud API verifies placement using the active spread plugin and reports distinct CaaS host
VMs. Its tenant-facing API does not expose physical laptop identity, so the API evidence cannot
independently prove which physical laptop a VM runs on.

The default tenant spec adds `~/.ssh/id_ed25519.pub`. Run the runner setup first or change
`tenant.yaml` to the public key path used on the runner.

## Preflight and apply

Run from the repository root:

```bash
paas/runner/setup-paas-runner.sh
iac-lab/paas-infra/preflight.sh
iac-lab/paas-infra/operator.sh plan
iac-lab/paas-infra/operator.sh apply
iac-lab/paas-infra/operator.sh rerun
```

`apply` adds the tenant SSH key, creates replicas, the router and the fixed campus port if
missing, waits for tenant API jobs, and verifies runtime state. `smoke` checks the returned
campus URL from the runner and confirms distinct hosts and active spread metadata.
`rerun` requires a clean VDC plan and an Ansible playbook run with `changed=0`.

Use a dedicated empty test tenant or prefix for initial testing. The workflow's feature branch
does not isolate the Cloud API or tenant; those are determined by its variables and secrets.
Infrastructure apply is manual by default. Keep it manual until the test tenant has been
confirmed. Manual apply and destroy dispatches must be run against the feature branch; the
branch still uses the tenant selected by repository variables and secrets.

## Destroy and rebuild

Destroy is deliberately guarded and intended only for the dedicated PaaS test tenant:

```bash
PAAS_DESTROY_APPROVED=yes iac-lab/paas-infra/operator.sh destroy
```

The GitHub workflow also requires typing `destroy` into its `confirm_destroy` input. Use it
only with the dedicated PaaS test tenant.

This deletes the named app, its router, its campus URL and any empty CaaS hosts in that tenant.
The tenant SSH public key remains registered. Re-run `operator.sh apply` to prove the tenant can
be rebuilt.
