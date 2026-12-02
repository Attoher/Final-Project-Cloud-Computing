#!/usr/bin/env bash
# setup-env.sh - first step of every job: Ansible on the PATH, and a place for the passwords
# outside the work folder (actions/checkout empties that folder on every run).
set -euo pipefail

venv=${VDC_CI_VENV:-$HOME/vdc-ci}
[ -x "$venv/bin/ansible-playbook" ] || { echo "::error::no Ansible in $venv: run runner/setup-runner.sh on this machine"; exit 1; }
echo "$venv/bin" >>"$GITHUB_PATH"

repo=${GITHUB_REPOSITORY//\//_}
dir=$HOME/.vdc-secrets/$repo-${VDC_PREFIX:-main}
mkdir -p "$dir" && chmod 700 "$dir"
echo "VDC_SECRETS_DIR=$dir" >>"$GITHUB_ENV"

[ -n "${VDC_API:-}" ] || { echo "::error::set the repository variable VDC_API"; exit 1; }
[ -n "${VDC_USER:-}" ] && [ -n "${VDC_PASS:-}" ] || { echo "::error::set the repository secrets VDC_USER and VDC_PASS"; exit 1; }
echo "tenant user $VDC_USER, API $VDC_API, VM prefix '${VDC_PREFIX:-}', passwords in $dir"
