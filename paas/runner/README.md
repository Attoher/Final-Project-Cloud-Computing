# PaaS GitHub Actions runner

The runner must be on a machine that can reach the configured Cloud API and CaaS add-on. The
PaaS bootstrap smoke test also requires access to the tenant container-host network.

## Install

Run as a normal user with sudo:

```bash
bash paas/runner/setup-paas-runner.sh
```

The script installs Docker, Python, Ansible, SSH, Git, curl, jq, and the required Ansible
collections. It creates a runner SSH key and prints only its public-key path. Add that public
key to the tenant by applying `iac-lab/paas-infra/tenant.yaml`.

Log out and back in after installation so the runner account receives the Docker group
membership. Verify `docker info` succeeds as that user.

## Register

In the target GitHub repository, open **Settings > Actions > Runners > New self-hosted runner**.
Use the repository URL and the short-lived token displayed by GitHub:

```bash
bash paas/runner/setup-paas-runner.sh \
  https://github.com/Attoher/Final-Project-Cloud-Computing \
  <SHORT_LIVED_REGISTRATION_TOKEN>
```

Do not commit the registration token, paste it into workflow variables, or save it in shell
startup files. Registration is deliberately an operator action and has not been run by the
repository workflow. The runner is configured with label `vdc`; verify it appears online in
GitHub settings.

## Repository configuration

Set repository variables:

- `VDC_API`
- `VDC_CONTAINERS`
- `VDC_PREFIX` (use a unique test prefix)
- Optional: `PAAS_BOOTSTRAP_NAME`, `PAAS_BOOTSTRAP_IMAGE`, `PAAS_BOOTSTRAP_PORT`,
  `PAAS_BOOTSTRAP_MEM_MB`, `PAAS_BOOTSTRAP_CPUS`

Set protected repository secrets:

- `VDC_USER`
- `VDC_PASS`

The workflow logs in for each run and does not persist bearer tokens. Keep infrastructure apply
manual until these values are confirmed to point at a dedicated test tenant.

## Verify and remove

```bash
iac-lab/paas-infra/preflight.sh
```

Check runner status at **Settings > Actions > Runners**. To remove it, stop and uninstall the
service from the runner directory with GitHub's documented `svc.sh` commands, then remove the
runner registration in repository settings. Do not delete the runner's SSH key until its tenant
access has been revoked.
