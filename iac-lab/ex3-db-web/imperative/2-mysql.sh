#!/usr/bin/env bash
# 2-mysql.sh - step 2, the imperative way: MySQL (MariaDB, Alpine's MySQL) on db1.
# The commands are what you would type by hand. A second run fails at CREATE DATABASE.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

# the website and phpMyAdmin connect from the tenant subnet (10.<vni>.20.0/24 -> 10.<vni>.20.%)
FROM=$(api GET /tenant/access | jq -r '.subnet | split(".")[0:3] | join(".") + ".%"')

say "MariaDB on $DB_VM"
put "$DB_VM" "$FILES/demo.sql" /root/demo.sql 600
as_root "$DB_VM" DB="$DB_NAME" FROM="$FROM" APP="$APP_USER" APP_PASS="$APP_PASS" \
        ADMIN="$ADMIN_USER" ADMIN_PASS="$ADMIN_PASS" <<'EOF'
apk add mariadb mariadb-client
/etc/init.d/mariadb setup                                      # the system tables
sed -i 's/^skip-networking/#skip-networking/' /etc/my.cnf.d/mariadb-server.cnf
printf '[mysqld]\nbind-address=0.0.0.0\n' > /etc/my.cnf.d/zz-network.cnf
rc-update add mariadb default
rc-service mariadb start

mariadb -e "CREATE DATABASE $DB"
mariadb "$DB" < /root/demo.sql
mariadb -e "CREATE USER '$APP'@'$FROM' IDENTIFIED BY '$APP_PASS'"
mariadb -e "GRANT SELECT, INSERT ON $DB.* TO '$APP'@'$FROM'"
mariadb -e "CREATE USER '$ADMIN'@'$FROM' IDENTIFIED BY '$ADMIN_PASS'"
mariadb -e "GRANT ALL PRIVILEGES ON *.* TO '$ADMIN'@'$FROM' WITH GRANT OPTION"
EOF
echo "MariaDB on $DB_VM: database $DB_NAME, users $APP_USER and $ADMIN_USER from $FROM"
