# iac-lab: infrastructure as code on vdc-cluster

Four examples, all through the cluster's cloud API as a normal tenant:

1. **Imperative vs declarative:** three VMs (two Alpine, one CirrOS), built once with a list of
   commands and once from a file that says what should exist.
2. **A web server:** one Alpine VM, declared with `vdc.py`, configured as an nginx web server
   with Ansible.
3. **A database and a website:** two Alpine VMs, MySQL on one, phpMyAdmin and a website on the
   other; built once with bash scripts (imperative) and once with Ansible only (declarative).
4. **CI/CD:** example 3 in a GitHub repository; a pipeline shows the plan on every pull
   request, applies on every merge, tests the website and reports drift every night.

## Before you start

You need a tenant user in the cloud API (user, password and address come from the lab staff),
an SSH key pair (`ssh-keygen -t ed25519` if you have none) and Python 3.10 or newer.
The examples use the `alpine` image with the `small` machine type (512 MB); if the API answers
`image alpine needs 1024 MB, flavor small has 512`, ask the staff to add the image with
`--mem 512`.

```bash
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt

export VDC_API=http://10.28.84.254:36100      # the lab PC's campus address
export VDC_USER=alice
export VDC_PASS='...'                          # never put it in a file you commit
```

VM names are unique in the whole cluster. When several groups share it, put your group in
the names (`g3-app1`): in the files below and in `imperative.py`.

## Example 1: imperative vs declarative

The goal is the same both ways: `app1` and `app2` (Alpine, flavor `small`) and `test1`
(CirrOS, flavor `tiny`).

### The imperative way: say how

`ex1-three-vms/imperative.py` is a list of commands, run in order:

```python
commands = [
    ("create app1",  "POST", "/tenant/vms", {"name": "app1",  "flavor": "small", "image": "alpine"}),
    ("create app2",  "POST", "/tenant/vms", {"name": "app2",  "flavor": "small", "image": "alpine"}),
    ("create test1", "POST", "/tenant/vms", {"name": "test1", "flavor": "tiny",  "image": "cirros"}),
]
```

```bash
python ex1-three-vms/imperative.py      # create app1: done ... create test1: done
python ex1-three-vms/imperative.py      # create app1: FAILED - 409 VM name app1 is taken
```

The second run fails: the script doesn't look at what exists. (`imperative.sh` is the same
with `hubctl` commands, for staff on the lab PC.)

Delete the three VMs before the declarative way (in `/docs`, or `DELETE /tenant/vms/app1` ...).

### The declarative way: say what

`ex1-three-vms/tenant.yaml`:

```yaml
vms:
  - {name: app1,  flavor: small, image: alpine}
  - {name: app2,  flavor: small, image: alpine}
  - {name: test1, flavor: tiny,  image: cirros}
```

```bash
python vdc.py plan  -f ex1-three-vms/tenant.yaml   # + vm app1, + vm app2, + vm test1
python vdc.py apply -f ex1-three-vms/tenant.yaml   # asks, then creates them (-y: don't ask)
python vdc.py apply -f ex1-three-vms/tenant.yaml   # no changes: the tenant matches the file
python vdc.py show                                 # status, power, address, ssh command
```

`vdc.py` reads the file (desired state) and the API (actual state), and acts only on the
difference:

| | | |
|---|---|---|
| `+` create | `-` delete | `~` replace: flavor or image changed (a VM can't be changed in place) |
| `>` start | `.` stop | `!` recreate: the VM is in error |

It remembers what this file created in `ex1-three-vms/.vdc-state.json`, like Terraform's
state file, and deletes only those VMs. Other VMs of the tenant are listed as "not managed by
this file" and left alone.

### Try this

1. **Drift.** Delete `test1` in `/docs` (`DELETE /tenant/vms/test1`). Run the imperative script:
   what happens? Run `vdc.py plan`: what does it see? `apply` repairs it.
2. **Power.** Add `power: off` to `app2`. Plan, apply. Then remove it again.
3. **Change.** Give `app1` the flavor `medium`. Why does the plan say "replace"?
4. **Remove** `app2` from the file. What does the plan do with it, and why doesn't it touch
   `web1` from example 2?

### Questions

- What does each way need to know about the current state of the tenant?
- Which way can you run every hour from a timer, safely? Why?
- `vdc.py` keeps a state file of what it created. What goes wrong if two students share a
  tenant but each has their own state file? And if one deletes the file?

## Example 2: a web server

One Alpine VM, then nginx on it. Both steps are declarative: the file says which VM should
exist, the playbook says how it should be configured.

**Step 1: the VM.** `ex2-web-server/tenant.yaml` puts your key in the tenant first, then
creates `web1`:

```yaml
keys:
  - ~/.ssh/id_ed25519.pub
vms:
  - {name: web1, flavor: small, image: alpine}
```

```bash
python vdc.py apply -f ex2-web-server/tenant.yaml
python vdc.py show                         # web1 ... ssh -p 460xx alpine@10.28.84.254
```

**Step 2: the inventory.** Each VM has its own SSH port on the lab PC's campus address.
`inventory.py` asks the API for them:

```bash
python inventory.py ex2-web-server/hosts.yml
```

**Step 3: the configuration.** `ex2-web-server/site.yml` installs nginx, puts a page in place
and keeps nginx running:

```bash
cd ex2-web-server
ansible-galaxy collection install community.general     # apk and doas, once
ansible -i hosts.yml web -m ping
ansible-playbook -i hosts.yml site.yml                  # changed=5 (4 tasks + the reload)
ansible-playbook -i hosts.yml site.yml                  # changed=0: nothing to do
```

Alpine guests become root with `doas`; Python is there because cloud-init needs it. The
tenant's internet switch must be on for `apk` (it is by default).

**See it.** From a computer on campus:
```bash
ssh -p 460xx alpine@10.28.84.254 wget -qO- localhost
```
or on the internet for a while: `POST /tenant/vms/web1/tunnels` with `{"protocol": "http"}`
returns a public `https://….trycloudflare.com` address.

### Try this

1. Change `message` in `site.yml` and run it. Which tasks report `changed`?
2. Log in and edit `/var/lib/nginx/html/index.html` by hand. Run
   `ansible-playbook -i hosts.yml site.yml --check --diff`: Ansible's own drift detection.
3. Delete `web1` and run steps 1 to 3 again. How long does it take to get the same server
   back? What would be lost if this were a real server?

## Example 3: a database and a website, bash vs Ansible

The same small system, built two ways:

| VM | What runs on it |
|---|---|
| `db1` | MySQL (MariaDB, Alpine's MySQL): database `demo`, table `messages` |
| `www1` | nginx + php-fpm: the example website at `/`, phpMyAdmin at `/phpmyadmin/` |

The website lists the rows of `messages` and adds new ones; phpMyAdmin shows the same table.
A campus port on the lab PC leads to `www1:80`. Two database users, both allowed only from the
tenant subnet: `app` (the website: read and add messages) and `dbadmin` (the phpMyAdmin login).
Their passwords are made on the first run and kept in `ex3-db-web/.secrets/`; both ways use the
same files.

Both ways need `VDC_API`, `VDC_USER`, `VDC_PASS` as above and the key `~/.ssh/id_ed25519.pub`.
VM names are unique in the whole cluster. When several groups share it, give yours a prefix:
`export VDC_PREFIX=g3-` makes `g3-db1` and `g3-www1`, in both ways.

### The imperative way: bash

Four scripts, run in order, then `destroy.sh`. They need `bash`, `curl`, `jq` and `ssh`
(`sudo apt install jq` if `jq` is missing).

```bash
cd ex3-db-web/imperative
bash 1-vms.sh          # key, db1, www1, campus port -> www1:80; waits for SSH
bash 2-mysql.sh        # db1: apk add mariadb, setup, listen on the network, database, users
bash 3-phpmyadmin.sh   # www1: nginx, php-fpm, phpMyAdmin pointed at db1
bash 4-website.sh      # www1: index.php + config.php; prints the two addresses
# or all four:  bash all.sh
```

Every step is a command you could type by hand: `curl` calls to the API, then `ssh -p <port>
alpine@<lab-pc> doas sh` with the commands for the VM. Nothing looks at what exists first, so
a second run fails:

```bash
bash 1-vms.sh          # FAILED: POST /tenant/vms -> 409 VM name db1 is taken
bash 2-mysql.sh        # fails: database 'demo' exists (ERROR 1007)
```

`bash destroy.sh` deletes both VMs (their campus port goes with them; the key stays).

### The declarative way: Ansible

Ansible does both halves: the VMs through the API (`ansible.builtin.uri`) and the software on
them. No inventory file: `vms.yml` asks `GET /tenant/access` for each VM's SSH port and adds the
VMs to the groups `db` and `web`.

| File | Says |
|---|---|
| `vars.yml` | the desired state: VMs, campus port, database name, users |
| `vms.yml` | the key, the VMs and the campus port exist, the VMs run |
| `mysql.yml` | `db1` runs MariaDB with database `demo`, the table and the two users |
| `phpmyadmin.yml` | `www1` runs nginx, php-fpm and phpMyAdmin pointed at `db1` |
| `website.yml` | `www1` has the website and its database settings |
| `site.yml` | all four in order |
| `smoke.yml` | checks only: the website answers with messages from the database, phpMyAdmin answers |
| `destroy.yml` | the VMs of `vars.yml` are gone |

```bash
cd ex3-db-web/declarative
ansible-galaxy collection install -r requirements.yml   # community.general, community.mysql; once
ansible-playbook site.yml          # creates and configures everything
ansible-playbook site.yml          # changed=0: nothing to do
ansible-playbook site.yml --check --diff   # what would change (VMs to create or start too), nothing is touched
ansible-playbook vms.yml smoke.yml # does it work?
ansible-playbook destroy.yml       # run it twice: the second run has nothing to delete
```

Every task first reads what exists and changes only what differs: `vms.yml` creates only
missing VMs, starts only stopped ones and opens only missing ports; `mysql_db`/`mysql_user`
create the database and users only if they are not there; `copy`/`template` write a file only
if its content differs. The table is loaded once, when the database is new. Each playbook
starts with `vms.yml`'s inventory, so run them together: `ansible-playbook vms.yml mysql.yml`.

Run only one of the two ways at a time on a tenant: they build the same VM names.

### See it

From a computer on campus (not from the lab PC itself):

```
http://<lab-pc>:47xxx/              the website (port printed by 4-website.sh or vms.yml)
http://<lab-pc>:47xxx/phpmyadmin/   user dbadmin, password in ex3-db-web/.secrets/dbadmin_password
```

Add a message on the website, then find it in phpMyAdmin under `demo` > `messages`.
Without a campus port: `ssh -p 460xx -L 8080:localhost:80 alpine@<lab-pc>`, then
`http://localhost:8080/`.

### Try this

1. **Rerun.** Run `all.sh` twice and `site.yml` twice. Where does each stop or report
   `changed`? What would you add to `2-mysql.sh` so it can run twice? (`IF NOT EXISTS`, a test
   before `setup`, ...) How much of the script is checks afterwards?
2. **Drift.** Delete `www1` (`DELETE /tenant/vms/www1` in `/docs`) and stop `db1`. Run
   `site.yml`: which tasks report `changed`? Is the data in `demo` still there? Then try the
   same with the bash scripts.
3. **Scale.** Add a third VM `www2` to `vars.yml` (group `web`) and a campus port for it. What
   does Ansible do on the next run? What would you have to change in the bash scripts?
4. **Flavor.** Set `db1` to `medium` in `vars.yml`. Why does `vms.yml` stop instead of changing
   it? What would you lose if it deleted and recreated `db1`?
5. **Secrets.** Delete `.secrets/app_password` and run `site.yml`. Which two tasks change, and
   why do they have to change together?

### Questions

- The bash scripts hard-code the order: VMs, database, phpMyAdmin, website. Where does the
  order still matter in the Ansible version, and where doesn't it?
- `2-mysql.sh` and `mysql.yml` do the same work. Which one would you trust to run every night
  from a timer?
- Both ways keep the database inside `db1`. What happens to the messages when `db1` is
  recreated? How would a real cloud keep them (volumes, backups, a managed database)?

## Example 4: CI/CD for example 3

Example 3's Ansible way, in a GitHub repository with a pipeline. Nobody runs `ansible-playbook`
by hand any more: the repository is the desired state, and the pipeline keeps the tenant equal
to it.

| When | Jobs | What you see |
|---|---|---|
| a pull request | check, plan | `site.yml --check --diff`: what a merge would change, in the job summary |
| a push to `main` (a merge) | check, apply | `site.yml`, then `smoke.yml`; the changed tasks in the job summary |
| every night, 01:00 | drift | `site.yml --check`; the job fails if the tenant differs from `main` |
| Actions > infra > Run workflow | apply, drift or destroy | by hand |

Two runs never overlap on the same tenant (`concurrency`), so two merges can't apply at once.

### Where the pipeline runs

GitHub's own machines can't reach the cluster, so the jobs run on a *self-hosted runner*: a
machine of yours that fetches its jobs from GitHub. It only connects out (HTTPS to github.com);
nothing on campus is opened. It must reach the cloud API and the VMs' SSH, so it runs on one of:

| Runner on | Repository variable | |
|---|---|---|
| a Linux PC on campus (Ubuntu or Debian) | | reaches `<lab-pc>:36100` and the SSH ports like your laptop; not the lab PC itself, which doesn't reach the SSH ports |
| an Ubuntu VM in the same tenant | `VDC_SSH_DIRECT=1` | Ansible reaches the VMs on their own address, port 22; the VM needs `medium` (Ubuntu wants 1 GB), and it counts against the quota |

The GitHub runner doesn't run on Alpine, and a VM of another tenant can't reach your VMs.

### Setting it up

```bash
# 1. a new repository with example 3 and the workflow
bash ex4-cicd/new-repo.sh ~/vdc-demo
#    create an empty, private repository on GitHub, then
cd ~/vdc-demo && git remote add origin git@github.com:<you>/vdc-demo.git && git push -u origin main
#    (this first push starts a run that stops at "set the repository variable": that's expected)
```

2. On GitHub, Settings > Secrets and variables > Actions:

   | Kind | Name | Value |
   |---|---|---|
   | secret | `VDC_USER`, `VDC_PASS` | your tenant user |
   | variable | `VDC_API` | `http://<lab-pc>:36100` |
   | variable | `VDC_PREFIX` | optional, e.g. `g3-` |
   | variable | `VDC_SSH_DIRECT` | `1` only for a runner VM in the tenant |

3. Settings > Actions > Runners > New self-hosted runner: copy the token (valid for an hour), then
   on the runner machine:

   ```bash
   bash setup-runner.sh https://github.com/<you>/vdc-demo <TOKEN>
   ```

   It installs Ansible in `~/vdc-ci`, makes an SSH key for the runner (the pipeline adds it to
   the tenant), and installs the runner as a service with the label `vdc`.

4. Actions > infra > Run workflow > `apply`. The first run takes a few minutes: it creates the
   VMs and sets them up. The passwords stay on the runner, in `~/.vdc-secrets/`.

Keep the repository private, or set Settings > Actions > "Require approval for all external
contributors": a self-hosted runner runs whatever code a job brings. The plan job skips pull
requests from forks.

### The daily work

```bash
git switch -c bigger-title
sed -i 's|<h1>Messages</h1>|<h1>Messages from vdc-cluster</h1>|' files/index.php
git commit -am "bigger title" && git push -u origin bigger-title
```

Open a pull request: the plan shows one changed task, "The page is in place" on `www1`. Merge it:
the apply copies that one file and the smoke test checks the page. No VM is touched.

### Try this

1. **Scale.** Add `www2` to `vars.yml` (group `web`) in a pull request. What does the plan show?
   After the merge, what did the apply do, and what didn't it touch?
2. **Drift.** Stop `db1` in the web console, or change `index.php` on `www1` by hand. Then
   Run workflow > `drift` (it also runs every night). What does it report? What puts it back?
3. **Break it.** Push a typo in `vars.yml`. Which job stops it, and before what?
4. **Bash in CI.** Add a job that runs example 3's `imperative/all.sh`. What happens on the second
   push? Why does CI need idempotent tools?
5. **Two environments.** A second tenant for `staging`: a second set of secrets, `VDC_PREFIX=stg-`,
   and an apply that runs on every merge to `staging`, while `main` needs an approval
   (Settings > Environments > required reviewers). What else has to differ between the two?
6. **A test copy per pull request** (needs a tenant with room for it). With `VDC_PREFIX=pr<N>-`
   a pull request could build its own copy, run the smoke test and destroy it. Write the job.

### Questions

- The pipeline holds a tenant password and runs with it. What could a bad pull request do, and
  which settings above stop it?
- The drift check runs `--check`. Why not just apply every night?
- The passwords live on the runner. What happens if the runner machine is replaced?

## Files

| File | |
|---|---|
| `vdc.py` | plan / apply / destroy / show for a `tenant.yaml` |
| `vdc_api.py` | the API client: login, calls, waiting for jobs |
| `inventory.py` | an Ansible inventory from `GET /tenant/access` |
| `ex1-three-vms/imperative.py` | example 1, imperative, through the API (`imperative.sh`: with hubctl) |
| `ex1-three-vms/tenant.yaml` | example 1, declarative |
| `ex2-web-server/tenant.yaml` | example 2: the VM and the key |
| `ex2-web-server/site.yml` | example 2: nginx |
| `ex3-db-web/imperative/` | example 3 in bash: `lib.sh`, `1-vms.sh` ... `4-website.sh`, `all.sh`, `destroy.sh` |
| `ex3-db-web/declarative/` | example 3 in Ansible: `vars.yml`, `vms.yml`, `mysql.yml`, `phpmyadmin.yml`, `website.yml`, `site.yml`, `destroy.yml` |
| `ex3-db-web/files/` | used by both: the table (`demo.sql`), the page (`index.php`), the nginx site |
| `ex3-db-web/declarative/smoke.yml` | example 3: does the website answer (used by example 4) |
| `ex4-cicd/infra.yml` | example 4: the workflow (check, plan, apply + smoke test, drift, destroy) |
| `ex4-cicd/new-repo.sh` | example 4: a new repository with example 3 and the workflow |
| `ex4-cicd/setup-env.sh`, `summary.sh` | example 4: first step of every job; the job summary |
| `ex4-cicd/runner/setup-runner.sh` | example 4: a self-hosted runner with Ansible, as a service |
