# vdcapi.sh: small helpers for the capacity scripts, sourced by them (not run on its own).
# Talks to the cloud API and the containers add-on through one base address: the portal, which
# passes /auth/, /tenant/, /provider/ and /addon/ on (vdc-portal/portal.py).
#   VDC_URL   base address, default http://127.0.0.1:8080 (on the hub host); from elsewhere
#             http://<lab-pc>:8080
#   VDC_USER, VDC_PASS   the account to log in with (a tenant user, or the provider)

VDC_URL=${VDC_URL:-http://127.0.0.1:8080}
ADDON=$VDC_URL/addon/containers

vdc_need() {
  local t
  for t in curl python3; do command -v "$t" >/dev/null || { echo "needs $t" >&2; exit 1; }; done
  [ -n "${VDC_USER:-}" ] && [ -n "${VDC_PASS:-}" ] || { echo "set VDC_USER and VDC_PASS" >&2; exit 1; }
}

vdc_login() {   # sets TOKEN
  vdc_need
  TOKEN=$(curl -fsS --data-urlencode "username=$VDC_USER" --data-urlencode "password=$VDC_PASS" \
            "$VDC_URL/auth/token" | python3 -c 'import sys, json; print(json.load(sys.stdin)["access_token"])') ||
    { echo "login as $VDC_USER failed at $VDC_URL" >&2; exit 1; }
}

vdc() {   # METHOD PATH [JSON]: one call with the token; PATH is absolute (/tenant/...) or a full URL
  local m=$1 p=$2 body=${3:-} url
  case $p in http*) url=$p ;; *) url=$VDC_URL$p ;; esac
  if [ -n "$body" ]; then
    curl -sS -X "$m" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d "$body" "$url"
  else
    curl -sS -X "$m" -H "Authorization: Bearer $TOKEN" "$url"
  fi
}

vdc_wait_job() {   # STATUS_URL [SECONDS]: follow an add-on job until it ends; prints its state
  local url=$1 limit=${2:-900} i st
  for ((i = 0; i < limit; i += 5)); do
    st=$(vdc GET "$VDC_URL$url" | python3 -c 'import sys, json; print(json.load(sys.stdin).get("state", "?"))' 2>/dev/null)
    case $st in finished|failed|unknown) echo "$st"; return 0 ;; esac
    sleep 5
  done
  echo "timeout"
}
