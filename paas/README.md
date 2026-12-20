# PaaS CLI and integration

The tenant CLI and IaC playbooks use only the Cloud API and CaaS container add-on; they do not
invoke `hubctl`, Docker or direct host access. The CaaS service manages container hosts internally.

## Environment

```bash
export VDC_API=http://127.0.0.1:36100
export VDC_CONTAINERS=http://127.0.0.1:8091
export VDC_USER=<tenant-user>
export VDC_PASS=<tenant-password>
```

The final CLI also accepts `VDC_API_URL` and `VDC_CAAS_URL`; these take precedence over the
repository-compatible `VDC_API` and `VDC_CONTAINERS` names. `VDC_JOB_TIMEOUT` optionally sets
the job wait limit in seconds.

`VDC_PASS` must come from an environment, secret store, or prompt. Never commit it.

The routed CLI also accepts `VDC_URL` for a unified API origin, or the split `VDC_API_URL` and
`VDC_CAAS_URL` endpoints above. Outside the hub host (a campus PC, the pipeline's runner) use
`VDC_API_URL=http://<lab-pc>:36100` and `VDC_CAAS_URL=http://<lab-pc>:8080`: the container service listens
on the hub host only, and the portal passes `/addon/containers` on to it. Set `VDC_ROUTER_VIA=campus` there
too: the CLI then uses the campus port of the router and Docker's state of the replicas instead of their
internal addresses. On the hub host leave it unset.

## Container CLI

```bash
python3 paas/paas.py list --json
python3 paas/paas.py deploy demo nginx:alpine --package small --replicas 2 \
  --campus-port 47100 --allow-new-hosts --env KEY=VALUE
python3 paas/paas.py ensure demo nginx:alpine --campus-port 47100 --allow-new-hosts
python3 paas/paas.py status demo
python3 paas/paas.py scale demo --replicas 3
python3 paas/paas.py logs demo
python3 paas/paas.py delete demo --yes
python3 paas/paas.py info
python3 paas/paas.py history
```

`deploy` and `ensure` create or reconcile app replicas, an nginx router and the campus URL. They
use `<app>-1`, `<app>-2`, ... for replicas and `<app>-router` for the router; replicas go to
different container hosts first, and share one when the tenant may have no more hosts. The router reports the actual campus URL as
`URL http://.../`. Provide `--campus-port` to require a fixed port; otherwise an existing URL is
preserved or the tenant API assigns the next available port. New CaaS hosts are not created unless
`--allow-new-hosts` is explicitly supplied. Without room on the existing hosts, the command then
fails before it creates anything.

All automation commands return process status `0` on success and a non-zero status on login,
HTTP, timeout, placement or job failure. The `--json` option is supported only by `list` and
excludes environment values. Destructive commands require explicit `--yes` in non-interactive
use. The pipeline adapter invokes the CLI without a shell, requires explicit app/image values, and
returns the campus URL reported by the router.

The staging workflow requires repository variable `PAAS_STAGING_APP` (a routed app name of up
to 23 characters); creating new container hosts is disabled unless
`PAAS_STAGING_ALLOW_NEW_HOSTS` is explicitly set to `true`. Configure
the API URLs as repository variables and credentials as protected secrets. A feature-branch
deploy still targets the tenant selected by those values; it is not an isolated environment.
The image pushed to GHCR must also be pullable by the CaaS hosts (for example, public or covered
by provider-side registry credentials); the tenant CLI does not configure registry credentials.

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
