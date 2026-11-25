#!/usr/bin/env bash
# 4-website.sh - step 4, the imperative way: the example website on www1's nginx, using the database on db1.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

DB_IP=$(guest "$DB_VM" ip)
CONF=$(mktemp); trap 'rm -f "$CONF"' EXIT
cat >"$CONF" <<EOF
<?php
// written by 4-website.sh
\$db_host = '$DB_IP';
\$db_user = '$APP_USER';
\$db_pass = '$APP_PASS';
\$db_name = '$DB_NAME';
EOF

say "the website on $WEB_VM"
put "$WEB_VM" "$CONF" /var/lib/nginx/html/config.php 640 root:nobody
put "$WEB_VM" "$FILES/index.php" /var/lib/nginx/html/index.php 644
as_root "$WEB_VM" <<'EOF'
rm -f /var/lib/nginx/html/index.html
rc-service nginx reload
EOF
api GET /tenant/ports | jq -r --arg n "$WEB_VM" \
    '.[] | select(.target == $n and .port == 80) | "website:    http://\(.connect)/\nphpMyAdmin: http://\(.connect)/phpmyadmin/"'
