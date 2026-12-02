# lib.sh - shared by the imperative scripts of example 3 (sourced, not run).
# shellcheck shell=bash disable=SC2034   # the settings are used by the scripts that source this file
# Needs bash, curl, jq, ssh. Settings come from the environment, as for vdc.py:
#   VDC_API  VDC_USER  VDC_PASS   (and VDC_SSH_HOST if the lab PC's address differs from the API's view)
#   VDC_PREFIX       put before the VM names (stg- -> stg-db1, stg-www1); empty by default
#   VDC_SECRETS_DIR  where the passwords are kept; default ex3-db-web/.secrets

set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
EX3=$(dirname "$HERE")                 # ex3-db-web/
FILES=$EX3/files

# ---- what to build (the declarative way keeps the same values in declarative/vars.yml)
DB_VM=${VDC_PREFIX:-}db1
WEB_VM=${VDC_PREFIX:-}www1
FLAVOR=small
IMAGE=alpine
DB_NAME=demo
APP_USER=app                           # the website: SELECT, INSERT on demo.*
ADMIN_USER=dbadmin                     # phpMyAdmin login: everything
SSH_PUBKEY=${SSH_PUBKEY:-$HOME/.ssh/id_ed25519.pub}

: "${VDC_API:?set VDC_API, VDC_USER and VDC_PASS first}"
: "${VDC_USER:?set VDC_USER}" "${VDC_PASS:?set VDC_PASS}"
VDC_API=${VDC_API%/}

# ---- passwords: made once, kept in ex3-db-web/.secrets/ (not in Git), shared with Ansible
SECRETS=${VDC_SECRETS_DIR:-$EX3/.secrets}
secret() {                             # secret NAME LENGTH
    local f=$SECRETS/$1
    if [ ! -s "$f" ]; then
        mkdir -p "$SECRETS" && chmod 700 "$SECRETS"
        (umask 077; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$2" >"$f")
    fi
    cat "$f"
}
APP_PASS=$(secret app_password 20)
ADMIN_PASS=$(secret dbadmin_password 20)
PMA_SECRET=$(secret pma_secret 32)     # phpMyAdmin's cookie key: exactly 32 bytes

say() { printf '\n== %s\n' "$*"; }

# ---- the cloud API
TOKEN=$(curl -sS -f -X POST "$VDC_API/auth/token" \
          --data-urlencode "username=$VDC_USER" --data-urlencode "password=$VDC_PASS" \
        | jq -r .access_token) || { echo "login as $VDC_USER failed" >&2; exit 1; }

api() {                                # api METHOD PATH [JSON]  -> response body; exits on 4xx/5xx
    local out code
    out=$(curl -sS -X "$1" "$VDC_API$2" -H "Authorization: Bearer $TOKEN" \
              ${3:+-H 'Content-Type: application/json' --data "$3"} -w '\n%{http_code}')
    code=${out##*$'\n'}; out=${out%$'\n'*}
    if [ "$code" -ge 400 ]; then
        echo "FAILED: $1 $2 -> $code $(jq -r '.detail // .' <<<"$out" 2>/dev/null || echo "$out")" >&2
        exit 1
    fi
    printf '%s' "$out"
}

job() {                                # job METHOD PATH [JSON]: start a job, wait until it ends
    local url state
    url=$(api "$@" | jq -r .status_url)
    while :; do
        state=$(api GET "$url" | jq -r .state)
        case $state in
            finished) return 0 ;;
            failed|unknown) echo "FAILED: $1 $2 -> job $state: $(api GET "$url" | jq -r '.error // ""')" >&2; exit 1 ;;
        esac
        sleep 2
    done
}

# ---- the VMs: each has its own SSH port on the lab PC's campus address
guest() {                              # guest NAME FIELD  (ip, ssh_port, user)
    api GET /tenant/access | jq -r --arg n "$1" --arg f "$2" '.guests[] | select(.name == $n) | .[$f]'
}
ssh_to() {                             # ssh_to NAME COMMAND...
    local host
    host=${VDC_SSH_HOST:-$(api GET /tenant/access | jq -r .jump_host)}
    ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$EX3/.vdc_known_hosts" \
        -p "$(guest "$1" ssh_port)" "$(guest "$1" user)@$host" "${@:2}"
}
as_root() {                            # as_root NAME [VAR=value...] < script   (doas, like Ansible's become)
    ssh_to "$1" doas env "${@:2}" sh -eux -s
}
put() {                                # put NAME LOCAL_FILE REMOTE_FILE MODE [OWNER:GROUP]
    ssh_to "$1" doas sh -c "'cat > $3 && chmod $4 $3 && chown ${5:-root:root} $3'" <"$2"
}
wait_ssh() {                           # a new VM needs a minute for cloud-init and sshd
    local i
    for i in $(seq 60); do
        ssh_to "$1" true 2>/dev/null && return 0
        sleep 5
    done
    echo "FAILED: no SSH to $1 after 5 minutes" >&2; exit 1
}
