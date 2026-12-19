# PaaS infrastructure module

This module provisions a real bootstrap app from an existing empty tenant. `vdc.py` adds the
tenant SSH public key; the CaaS add-on creates the first container host VM automatically when
the playbook creates the bootstrap container. No provider-side tenant creation or Rahman CLI is
required.

The default app is `traefik/whoami:v1.10.1`, named `<VDC_PREFIX>paas-smoke`. It is internal to
the tenant and listens on container port 80. The runner must be able to reach the CaaS API and
the tenant's container-host network for the HTTP smoke test.

## Required configuration

Provide these values through the environment or repository variables/secrets:

- `VDC_API`: Cloud API base URL.
- `VDC_CONTAINERS`: CaaS add-on base URL.
- `VDC_USER`, `VDC_PASS`: tenant credentials.
- `VDC_PREFIX`: optional unique prefix for the bootstrap container.
- `PAAS_BOOTSTRAP_NAME`: optional full container name override.
- `PAAS_BOOTSTRAP_IMAGE`, `PAAS_BOOTSTRAP_PORT`, `PAAS_BOOTSTRAP_MEM_MB`,
  `PAAS_BOOTSTRAP_CPUS`: optional desired app settings.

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

`apply` adds the SSH key, creates the CaaS container and first host if missing, waits for the
job, and verifies runtime state. `smoke` checks the actual HTTP endpoint from the runner.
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

This deletes the named bootstrap container and any empty CaaS hosts in that tenant. The tenant
SSH public key remains registered. Re-run `operator.sh apply` to prove the tenant can be rebuilt.
