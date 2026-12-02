#!/usr/bin/env bash
# setup-runner.sh REPO_URL TOKEN [NAME] - turn this machine into a self-hosted GitHub Actions runner
# for example 4. Run it as a normal user with sudo (not as root), on Ubuntu or Debian:
#   - a Linux PC on campus that reaches <lab-pc>:36100 and the guests' SSH ports (not the lab PC itself), or
#   - an Ubuntu VM in the same tenant as the example (then set VDC_SSH_DIRECT=1 in the repository)
# TOKEN: repository > Settings > Actions > Runners > New self-hosted runner (valid for one hour).
set -euo pipefail

url=${1:?usage: setup-runner.sh REPO_URL TOKEN [NAME]}
token=${2:?usage: setup-runner.sh REPO_URL TOKEN [NAME]}
name=${3:-vdc-$(hostname)}
dir=$HOME/actions-runner
venv=$HOME/vdc-ci

[ "$(id -u)" != 0 ] || { echo "run as a normal user (with sudo), not as root"; exit 1; }
case $(uname -m) in x86_64) arch=x64 ;; aarch64) arch=arm64 ;; *) echo "unsupported CPU $(uname -m)"; exit 1 ;; esac

echo "== packages"
sudo apt-get update -q
sudo apt-get install -y -q curl jq git openssh-client python3-venv

echo "== Ansible in $venv"
[ -x "$venv/bin/ansible-playbook" ] || python3 -m venv "$venv"
"$venv/bin/pip" install -q --upgrade pip ansible          # includes community.general and community.mysql

echo "== SSH key for the tenant's VMs (vms.yml adds it to the tenant)"
[ -f "$HOME/.ssh/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -f "$HOME/.ssh/id_ed25519" -C "$name"

echo "== GitHub Actions runner in $dir"
if [ ! -x "$dir/config.sh" ]; then
    tag=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name)
    mkdir -p "$dir"
    curl -fsSL "https://github.com/actions/runner/releases/download/$tag/actions-runner-linux-$arch-${tag#v}.tar.gz" |
        tar xz -C "$dir"
    sudo "$dir/bin/installdependencies.sh"
fi
cd "$dir"
./config.sh --unattended --url "$url" --token "$token" --name "$name" --labels vdc --replace
sudo ./svc.sh install "$(id -un)"
sudo ./svc.sh start

echo
echo "runner '$name' (label vdc) is running as a service; it shows under Settings > Actions > Runners."
echo "Its SSH key: $HOME/.ssh/id_ed25519.pub"
