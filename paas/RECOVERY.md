# PaaS recovery

## API or login failure

1. Confirm `VDC_API` and `VDC_CONTAINERS` are reachable.
2. Run `python3 paas/healthcheck.py`.
3. Confirm `VDC_USER` can authenticate and has container-host quota.
4. Refresh the token: both PaaS clients log in per process/run.

Do not reuse a token from a previous run or save it in the repository.

## CaaS host or container failure

1. Run `python3 paas/paas.py info --json`.
2. Inspect `python3 paas/paas.py history --json`.
3. Check the specific container logs with `python3 paas/paas.py logs <name> --json`.
4. For a PaaS router app, run `paas/router/paasrouter.py status <app>` and `heal <app>`.

Lost container-host recovery and the runner runbook are already described in
`VDC-LAPTOP-ALL-IN-ONE-SETUP-PAAS.md`.

## Idempotency

After infrastructure or application configuration changes:

1. Run the plan/check mode first.
2. Apply once.
3. Apply a second time.
4. Require no remaining plan changes and no Ansible `changed` tasks.
5. Run the health check and one real-page smoke test.

Stop the pipeline if the rerun reports drift or changed tasks.

## Registry failure

1. Verify registry login on the runner.
2. Verify DNS, HTTPS, and registry credentials.
3. Keep the previous image tag.
4. Do not promote a failed image to production.
5. Re-authenticate and retry the push before deployment.

## Credential rotation

1. Create or rotate the tenant account and SSH key.
2. Add the new values to repository secrets outside pull-request-fork execution.
3. Run the health check and a non-destructive PaaS status/smoke test.
4. Revoke the old tenant password or SSH key.
5. Remove runner-local copies only after the new credentials are verified.
