#!/usr/bin/env bash
set -euo pipefail

repo_url=${1:-}
registration_token=${2:-}
runner_name=${3:-paas-$(hostname)}

if [ "$(id -u)" -eq 0 ]; then
  echo "run as a normal user with sudo, not as root" >&2
  exit 1
fi

echo "== PaaS runner packages"
sudo apt-get update -q
sudo apt-get install -y -q curl git openssh-client python3 python3-venv jq docker.io
sudo systemctl enable --now docker
sudo usermod -aG docker "$(id -un)"
sudo docker info >/dev/null

VENV=${PAAS_CI_VENV:-$HOME/vdc-ci}
if [ ! -x "$VENV/bin/ansible-playbook" ]; then
  python3 -m venv "$VENV"
  "$VENV/bin/pip" install -q --upgrade pip ansible
  "$VENV/bin/ansible-galaxy" collection install community.general community.mysql
fi

if [ ! -f "$HOME/.ssh/id_ed25519" ]; then
  ssh-keygen -q -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519" -C "paas-$(hostname)"
fi

mkdir -p "$HOME/.paas-secrets"
chmod 700 "$HOME/.paas-secrets"

echo "PaaS runner setup complete"
echo "SSH public key: $HOME/.ssh/id_ed25519.pub"
echo "Ansible: $VENV/bin/ansible-playbook"
echo "Docker: $(docker --version)"
echo "Log out and back in once so the runner user receives Docker group membership."

if [ -n "$repo_url" ] || [ -n "$registration_token" ]; then
  [ -n "$repo_url" ] && [ -n "$registration_token" ] || {
    echo "runner registration requires REPO_URL and REGISTRATION_TOKEN" >&2
    exit 1
  }

  RUNNER_DIR=${PAAS_RUNNER_DIR:-$HOME/actions-runner}
  if [ ! -x "$RUNNER_DIR/config.sh" ]; then
    arch=$(uname -m)
    case "$arch" in
      x86_64) runner_arch=x64 ;;
      aarch64) runner_arch=arm64 ;;
      *) echo "unsupported runner CPU: $arch" >&2; exit 1 ;;
    esac
    tag=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name)
    mkdir -p "$RUNNER_DIR"
    curl -fsSL "https://github.com/actions/runner/releases/download/$tag/actions-runner-linux-$runner_arch-${tag#v}.tar.gz" |
      tar xz -C "$RUNNER_DIR"
    sudo "$RUNNER_DIR/bin/installdependencies.sh"
  fi

  cd "$RUNNER_DIR"
  ./config.sh --unattended --url "$repo_url" --token "$registration_token" \
    --name "$runner_name" --labels vdc --replace
  sudo ./svc.sh install "$(id -un)"
  sudo ./svc.sh start
  echo "PaaS runner '$runner_name' registered and started with label vdc"
else
  echo "Runner registration skipped; rerun with REPO_URL REGISTRATION_TOKEN [NAME]"
fi
