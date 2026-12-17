# PaaS CLI and integration

The PaaS implementation uses only the Cloud API and CaaS container add-on. It does not use
`hubctl`, Docker, SSH, or imperative provisioning scripts.

## Environment

```bash
export VDC_API=http://127.0.0.1:36100
export VDC_CONTAINERS=http://127.0.0.1:8091
export VDC_USER=<tenant-user>
export VDC_PASS=<tenant-password>
```

`VDC_PASS` must come from an environment, secret store, or prompt. Never commit it.

For the full PaaS router CLI, the setup runbook also supports `VDC_URL` and `VDC_ROUTER_VIA`.
The router implementation authenticates against the portal/API and is documented in
`router/README.md`.

## Container CLI

```bash
python3 paas/paas.py list --json
python3 paas/paas.py deploy demo nginx:alpine --package small --env KEY=VALUE --json
python3 paas/paas.py scale demo --replicas 3 --json
python3 paas/paas.py logs demo --json
python3 paas/paas.py delete demo --yes --json
python3 paas/paas.py info --json
python3 paas/paas.py history --json
```

All automation commands return process status `0` on success and a non-zero status on login,
HTTP, timeout, or job failure. `--json` returns a single JSON result and skips destructive
confirmation for `delete`.

## Health check

```bash
python3 paas/healthcheck.py
```

The check authenticates with `VDC_USER`/`VDC_PASS`, calls the CaaS hosts and containers endpoints,
and exits non-zero if the control plane cannot answer.

## API surface

| Area | Endpoint |
|---|---|
| Tenant login | `POST /auth/token` |
| Containers | `GET/POST /addon/containers` |
| Container delete/logs | `DELETE/GET /addon/containers/<name>` and `/logs` |
| Container hosts | `GET /addon/containers/hosts` |
| CaaS configuration | `GET /addon/containers/config` |
| Job status | CaaS `status_url`, from the create/delete response |
| Tenant jobs/VM state | `GET /tenant/jobs/<id>` and `GET /tenant/vms?state=true` |

The PaaS router additionally uses the fixed-campus-port API and signed router-control endpoint.
Those contracts and recovery behavior are described in `router/README.md`.
