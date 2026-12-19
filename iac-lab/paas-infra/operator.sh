#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
IAC=$(cd "$HERE/.." && pwd)
TENANT="$HERE/tenant.yaml"

cd "$IAC"

usage() {
  cat <<'EOF'
usage: paas-infra/operator.sh {plan|apply|rerun|smoke|destroy}

plan   - show VDC and Ansible changes without applying
apply  - apply tenant state, then run PaaS smoke check
rerun  - require VDC plan clean and Ansible changed=0
smoke  - run PaaS CaaS health playbook
destroy - require PAAS_DESTROY_APPROVED=yes
EOF
}

require_credentials() {
  : "${VDC_API:?set VDC_API}"
  : "${VDC_USER:?set VDC_USER}"
  : "${VDC_PASS:?set VDC_PASS}"
  : "${VDC_CONTAINERS:?set VDC_CONTAINERS}"
}

action=${1:-}
case "$action" in
  plan)
    require_credentials
    python3 vdc.py plan -f "$TENANT"
    ansible-playbook paas-infra/site.yml --check --diff
    ;;
  apply)
    require_credentials
    paas-infra/preflight.sh
    python3 vdc.py apply -y -f "$TENANT"
    ansible-playbook paas-infra/site.yml
    ansible-playbook paas-infra/smoke.yml
    ;;
  rerun)
    require_credentials
    plan_output=$(python3 vdc.py plan -f "$TENANT")
    printf '%s\n' "$plan_output"
    if grep -Eiq 'to create|to replace|to recreate|to delete|to start|to stop' <<<"$plan_output"; then
      echo "VDC plan is not idempotent" >&2
      exit 1
    fi
    ansible_output=$(ansible-playbook paas-infra/site.yml)
    printf '%s\n' "$ansible_output"
    if grep -Eq 'changed=[1-9]' <<<"$ansible_output"; then
      echo "PaaS Ansible state is not idempotent" >&2
      exit 1
    fi
    ansible-playbook paas-infra/smoke.yml
    ;;
  smoke)
    require_credentials
    paas-infra/preflight.sh
    ansible-playbook paas-infra/smoke.yml
    ;;
  destroy)
    require_credentials
    [ "${PAAS_DESTROY_APPROVED:-}" = "yes" ] || {
      echo "Set PAAS_DESTROY_APPROVED=yes before destroy" >&2
      exit 1
    }
    PAAS_DESTROY_APPROVED=yes ansible-playbook paas-infra/destroy.yml
    python3 vdc.py destroy -y -f "$TENANT"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
