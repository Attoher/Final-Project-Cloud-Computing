#!/usr/bin/env bash
# 3-phpmyadmin.sh - step 3, the imperative way: nginx + php-fpm + phpMyAdmin on www1,
# pointed at the database on db1.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

DB_IP=$(guest "$DB_VM" ip)
CONF=$(mktemp); trap 'rm -f "$CONF"' EXIT
cat >"$CONF" <<EOF
<?php
// written by 3-phpmyadmin.sh
\$cfg['blowfish_secret'] = '$PMA_SECRET';
\$cfg['Servers'][1]['auth_type'] = 'cookie';
\$cfg['Servers'][1]['host'] = '$DB_IP';
\$cfg['Servers'][1]['AllowNoPassword'] = false;
\$cfg['TempDir'] = '/var/lib/phpmyadmin/tmp';
EOF

say "nginx, php-fpm and phpMyAdmin on $WEB_VM"
as_root "$WEB_VM" <<'EOF'
apk add nginx php83-fpm phpmyadmin
mkdir -p /var/lib/phpmyadmin/tmp
chown nobody:nobody /var/lib/phpmyadmin/tmp
chmod 755 /etc/phpmyadmin
ln -sfn /etc/phpmyadmin/config.inc.php /usr/share/webapps/phpmyadmin/config.inc.php
ln -sfn /usr/share/webapps/phpmyadmin /var/lib/nginx/html/phpmyadmin
EOF
put "$WEB_VM" "$CONF" /etc/phpmyadmin/config.inc.php 640 root:nobody
put "$WEB_VM" "$FILES/nginx-site.conf" /etc/nginx/http.d/default.conf 644
as_root "$WEB_VM" <<'EOF'
rc-update add php-fpm83 default
rc-update add nginx default
rc-service php-fpm83 start
rc-service nginx start
EOF
echo "phpMyAdmin on $WEB_VM: /phpmyadmin/, server $DB_IP, login $ADMIN_USER (password in .secrets/dbadmin_password)"
