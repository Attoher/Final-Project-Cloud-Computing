# PaaS infrastructure module

This module packages the proven PaaS setup using the existing declarative VDC tool.
Container hosts remain dynamic CaaS objects; they are not created with imperative scripts.

## Commands

Run from `fp-cloud2023/iac-lab`:

```bash
export VDC_API=http://127.0.0.1:36100
export VDC_USER=<tenant>
export VDC_PASS=<secret>
export VDC_CONTAINERS=http://127.0.0.1:8091

python3 vdc.py plan -f paas-infra/tenant.yaml
python3 vdc.py apply -y -f paas-infra/tenant.yaml
python3 vdc.py plan -f paas-infra/tenant.yaml

ansible-playbook paas-infra/site.yml --check --diff
ansible-playbook paas-infra/site.yml
ansible-playbook paas-infra/site.yml
```

The second plan must show no changes. The second playbook run must report `changed=0`.

Use the single operator wrapper when credentials are configured:

```bash
iac-lab/paas-infra/preflight.sh
iac-lab/paas-infra/operator.sh plan
iac-lab/paas-infra/operator.sh apply
iac-lab/paas-infra/operator.sh rerun
```

## Destroy

```bash
PAAS_DESTROY_APPROVED=yes ansible-playbook paas-infra/destroy.yml
python3 vdc.py destroy -y -f paas-infra/tenant.yaml
```
