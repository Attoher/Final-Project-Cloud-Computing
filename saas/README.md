# CloudNotes SaaS Application (`saas/`)

Multi-tenant Notes SaaS built for **Part 2 (Deliverable D4)** so it runs statelessly across PaaS replicas behind `paas/router/paasrouter.py` and exposes usage metrics for metering (`vdc_meter.py`).

## Features
- **Multi-tenant customer isolation:** Customer sign-up (`/signup`, `/api/signup`), login (`/login`, `/api/login`), and per-user note ownership (`403 Forbidden` on cross-tenant API access).
- **Stateless multi-replica sessions:** Signed Flask session cookies keyed by `SECRET_KEY` so customers stay logged in across round-robin PaaS replicas.
- **Dual database backend:**
  - Default local/CI mode: SQLite (`SQLITE_PATH`, default `/tmp/cloudnotes.db`).
  - Shared multi-replica PaaS mode: MySQL/MariaDB via `DATABASE_URL=mysql://user:pass@host:3306/cloudnotes`.
- **CI/CD & Metering endpoints:**
  - `GET /health` -> `200 {"status": "ok", "replica": "<hostname>"}` (DB readiness check for CI smoke tests).
  - `GET /metrics` -> `200` JSON with `requests_total`, `customers_count`, and per-customer `notes_count` & `requests`.
- **Replica visibility:** Footer displays `Served by replica: <hostname>` for live scaling & Laptop Pull demos.

## Local Verification
~~~bash
python3 -m venv saas/.venv
saas/.venv/bin/pip install -r saas/requirements.txt
saas/.venv/bin/ruff check saas/app.py saas/tests
saas/.venv/bin/pytest -v saas/tests
docker build -t cloudnotes-saas:local saas
~~~

## Canonical CI/CD pipeline

`.github/workflows/saas-cicd.yml` is the only CloudNotes SaaS deployment workflow.
`.github/workflows/paas-app.yml` is a generic PaaS application example and must not be used
as a CloudNotes release path.

The CloudNotes workflow:

1. Runs Ruff and Pytest before any build or deployment.
2. Builds and locally smoke-tests `ghcr.io/<owner>/<repo>/cloudnotes-saas:<commit-sha>`.
3. Deploys the immutable SHA image to the staging PaaS app.
4. Smoke-tests staging `/health` and `/`.
5. Deploys the same SHA image to production with rolling PaaS replacement.
6. Smoke-tests production `/health` and `/`.
7. Redeploys `SAAS_LAST_GOOD_SHA` and tests it again if the production deploy or smoke fails.

Use the protected GitHub production Environment for `SAAS_LAST_GOOD_SHA`. Before the first
automatic production deployment, set it to the SHA of a known-running production image.
The workflow updates it only after a successful production deploy and smoke test.

## GitHub runner configuration

Configure the repository or Environment as follows:

| Name | Location | Purpose |
|---|---|---|
| `VDC_API_URL` | variable | Tenant Cloud API |
| `VDC_CAAS_URL` | variable | Tenant CaaS API |
| `VDC_USER` | secret | Separate pipeline tenant account |
| `VDC_PASS` | secret | Pipeline tenant password |
| `SAAS_STAGING_APP` | variable | Staging routed app name |
| `SAAS_PRODUCTION_APP` | variable | Production routed app name |
| `SAAS_STAGING_REPLICAS` | variable | Optional staging replica count, default `2` |
| `SAAS_PRODUCTION_REPLICAS` | variable | Optional production replica count, default `2` |
| `SAAS_STAGING_ALLOW_NEW_HOSTS` | variable | Explicitly allow staging host creation |
| `SAAS_PRODUCTION_ALLOW_NEW_HOSTS` | variable | Explicitly allow production host creation |
| `SAAS_SECRET_KEY` | protected secret | Shared signed-session key for every replica |
| `SAAS_DATABASE_URL` | protected secret | Shared database URL used by every replica |
| `SAAS_LAST_GOOD_SHA` | production Environment variable | Verified production image tag |
| `SAAS_VARIABLES_TOKEN` | protected secret | PAT allowed to update the production Environment variable |

The runner must be a self-hosted GitHub runner labelled `vdc`, be outside the cluster, reach
the campus URLs, and have Docker and the PaaS CLI dependencies. Images must be pullable by CaaS
hosts through public GHCR access or provider-side registry credentials. The PaaS CLI does not
configure CaaS registry credentials.

## Runtime Environment Variables (PaaS `env`)
| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `80` (Docker) / `5000` (`python3`) | Listening HTTP port |
| `SECRET_KEY` | `dev-cloudnotes-secret-key` | Shared signing key across all replicas |
| `DATABASE_URL` | *(empty -> SQLite)* | Shared MySQL/MariaDB URL for multi-replica state |
| `SQLITE_PATH` | `/tmp/cloudnotes.db` | SQLite path when `DATABASE_URL` is unset |
