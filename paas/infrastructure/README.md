# PaaS infrastructure automation

The completed laptop setup is the source runbook:
`/home/eggseed/projects/VDC-LAPTOP-ALL-IN-ONE-SETUP-PAAS.md`.

Use the existing declarative tools rather than imperative scripts:

```bash
cd /home/eggseed/projects/fp-cloud2023/iac-lab
python3 vdc.py plan -f <paas-tenant.yaml>
python3 vdc.py apply -f <paas-tenant.yaml>
python3 vdc.py plan -f <paas-tenant.yaml>
```

For guest configuration, generate an inventory and run Ansible in check/diff mode first:

```bash
cd /home/eggseed/projects/fp-cloud2023/iac-lab
python3 inventory.py <hosts.yml>
ansible-playbook -i <hosts.yml> <site.yml> --check --diff
ansible-playbook -i <hosts.yml> <site.yml>
ansible-playbook -i <hosts.yml> <site.yml>
```

The second Ansible run must report `changed=0`. The second `vdc.py plan` must report no changes.
The PaaS pipeline must stop if either check fails.

## Secrets

Set credentials only in repository secrets or a protected runner environment:

- `VDC_USER`
- `VDC_PASS`
- SSH private key for the tenant runner
- Container-registry credentials

Generate API bearer tokens per run. Do not commit passwords, bearer tokens, private keys, or
database/application secrets.
