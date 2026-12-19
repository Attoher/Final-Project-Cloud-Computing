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

## Runtime Environment Variables (PaaS `env`)
| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `80` (Docker) / `5000` (`python3`) | Listening HTTP port |
| `SECRET_KEY` | `dev-cloudnotes-secret-key` | Shared signing key across all replicas |
| `DATABASE_URL` | *(empty -> SQLite)* | Shared MySQL/MariaDB URL for multi-replica state |
| `SQLITE_PATH` | `/tmp/cloudnotes.db` | SQLite path when `DATABASE_URL` is unset |
