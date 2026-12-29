#!/usr/bin/env bash
#
# Installs Zabbix 8.0 LTS server (MariaDB + Apache, no agent) on Rocky Linux 9,
# on a machine that already runs Docker and PostgreSQL/TimescaleDB.
#
#   Usage:  sudo bash install-zabbix.sh
#
# - Never runs "dnf update", and blocks changes to Docker/PostgreSQL/TimescaleDB.
# - MariaDB listens on 127.0.0.1:3306 and the web page on 127.0.0.1:8080 only.
# - Stops at the first error. Safe to run again: use the same database password.

set -Eeuo pipefail

WEB_PORT=8080
REPO_RPM="https://repo.zabbix.com/zabbix/8.0/release/rocky/9/noarch/zabbix-release-latest-8.0.el9.noarch.rpm"
PROTECTED="docker*,containerd*,postgresql*,timescaledb*"
SERVER_CONF=/etc/zabbix/zabbix_server.conf
HTTPD_CONF=/etc/httpd/conf/httpd.conf
IMPORT_DONE=/root/.zabbix-schema-imported
TRUST_CHANGED=0

step() { printf '\n==> %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

cleanup() {
    if [[ $TRUST_CHANGED -eq 1 ]]; then
        mariadb -e "SET GLOBAL log_bin_trust_function_creators = 0;" || true
    fi
}
trap cleanup EXIT
trap 'printf "\nStopped: the command on line %s failed. Nothing after it was run.\n" "$LINENO" >&2' ERR

# Fails if a port is in use by anything other than the expected program.
check_port() {
    local port=$1 allowed=$2 used
    used=$(ss -H -tlnp "sport = :$port")
    if [[ -n $used ]] && ! grep -Eq "\"($allowed)\"" <<<"$used"; then
        die "Port $port is already in use:
$used"
    fi
}

# ---------------------------------------------------------------- 1. Checks
step "1/7 Checking this server"
[[ $EUID -eq 0 ]] || die "Run this as root: sudo bash $0"

# shellcheck source=/dev/null
. /etc/os-release
[[ $ID == rocky && $VERSION_ID == 9* ]] || die "This script is for Rocky Linux 9. Found: $PRETTY_NAME"

check_port "$WEB_PORT" "httpd"
check_port 3306 "mariadbd|mysqld"
check_port 10051 "zabbix_server"
echo "OK: ports $WEB_PORT, 3306 and 10051 are available."

echo
echo "Choose a password for the Zabbix database."
echo "At least 12 characters. Use only letters, numbers, and . _ -"
read -rsp "Password: " DB_PASS; echo
read -rsp "Repeat it: " DB_PASS2; echo
[[ $DB_PASS == "$DB_PASS2" ]] || die "The passwords do not match."
[[ $DB_PASS =~ ^[A-Za-z0-9._-]{12,}$ ]] || die "Use at least 12 characters: letters, numbers, and . _ - only."

# -------------------------------------------------------------- 2. Packages
step "2/7 Installing packages"
dnf module enable mariadb:10.11 php:8.3 -y
rpm -q zabbix-release >/dev/null || rpm -Uvh "$REPO_RPM"
dnf clean all

echo
echo "Read the summary below before you answer y."
echo "dnf may also ask you to accept the Zabbix signing key."
dnf install --exclude="$PROTECTED" \
    mariadb-server zabbix-server-mysql zabbix-web-mysql \
    zabbix-apache-conf zabbix-sql-scripts zabbix-selinux-policy

# ------------------------------------------ 3. Keep MariaDB and web private
step "3/7 Limiting MariaDB and the web page to this server"
printf '[mysqld]\nbind-address=127.0.0.1\n' > /etc/my.cnf.d/zabbix-local.cnf

[[ -f $HTTPD_CONF.before-zabbix ]] || cp -p "$HTTPD_CONF" "$HTTPD_CONF.before-zabbix"
sed -i "s/^Listen 80\$/Listen 127.0.0.1:$WEB_PORT/" "$HTTPD_CONF"
grep -qx "Listen 127.0.0.1:$WEB_PORT" "$HTTPD_CONF" || die "Could not set the port in $HTTPD_CONF"

# Docker already uses 443, so Apache must not try to open it.
if grep -q '^Listen 443' /etc/httpd/conf.d/ssl.conf 2>/dev/null; then
    mv /etc/httpd/conf.d/ssl.conf /etc/httpd/conf.d/ssl.conf.disabled
fi
httpd -t

# -------------------------------------------------------------- 4. Database
step "4/7 Creating the database"
systemctl enable mariadb
systemctl restart mariadb
mariadb <<SQL
CREATE DATABASE IF NOT EXISTS zabbix CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;
CREATE USER IF NOT EXISTS 'zabbix'@'localhost' IDENTIFIED BY '$DB_PASS';
ALTER USER 'zabbix'@'localhost' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON zabbix.* TO 'zabbix'@'localhost';
SQL

# ---------------------------------------------------------------- 5. Schema
step "5/7 Importing the Zabbix schema"
tables=$(mariadb -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='zabbix';")
if [[ -f $IMPORT_DONE && $tables -gt 0 ]]; then
    echo "Already imported, skipping."
elif [[ $tables -gt 0 ]]; then
    die "The 'zabbix' database already has $tables tables, but this script did not finish importing them.
If an earlier run was interrupted and the database holds nothing you need, delete it and run this again:
    sudo mariadb -e 'DROP DATABASE zabbix;'"
else
    schema=$(rpm -ql zabbix-sql-scripts | grep 'mysql/server.sql.gz$') || die "Schema file not found in zabbix-sql-scripts."
    echo "This can take a few minutes with no output. Do not interrupt it."
    mariadb -e "SET GLOBAL log_bin_trust_function_creators = 1;"
    TRUST_CHANGED=1
    zcat "$schema" | MYSQL_PWD="$DB_PASS" mariadb --default-character-set=utf8mb4 -uzabbix zabbix
    mariadb -e "SET GLOBAL log_bin_trust_function_creators = 0;"
    TRUST_CHANGED=0
    touch "$IMPORT_DONE"
    echo "Import finished."
fi

# --------------------------------------------------------- 6. Server config
step "6/7 Saving the database password in $SERVER_CONF"
[[ -f $SERVER_CONF.before-zabbix ]] || cp -p "$SERVER_CONF" "$SERVER_CONF.before-zabbix"
sed -i -E -f /dev/stdin "$SERVER_CONF" <<SED
s|^#? ?DBPassword=.*|DBPassword=$DB_PASS|
SED
[[ $(grep -c '^DBPassword=' "$SERVER_CONF") -eq 1 ]] || die "Check the DBPassword line in $SERVER_CONF"

# ----------------------------------------------------------------- 7. Start
step "7/7 Starting Zabbix"
if command -v selinuxenabled >/dev/null && selinuxenabled; then
    setsebool -P httpd_can_connect_zabbix on
fi
systemctl enable zabbix-server httpd php-fpm
systemctl restart zabbix-server php-fpm httpd
sleep 8

failed=0
for svc in mariadb zabbix-server httpd php-fpm; do
    state=$(systemctl is-active "$svc" || true)
    printf '  %-15s %s\n' "$svc" "$state"
    [[ $state == active ]] || failed=1
done
if [[ $failed -eq 1 ]]; then
    echo
    echo "Last lines of the Zabbix log:"
    tail -n 30 /var/log/zabbix/zabbix_server.log 2>/dev/null || true
    die "A service is not running. For details: journalctl -u SERVICE_NAME -n 50"
fi

cat <<DONE

Zabbix server is installed and running.

1. On your OWN computer, run this and leave it open:
     ssh -L $WEB_PORT:localhost:$WEB_PORT ${SUDO_USER:-rocky}@SERVER_IP

2. Open http://localhost:$WEB_PORT/zabbix and finish the wizard,
   using the database password you chose.

3. Log in as Admin with password zabbix, then change that password.
DONE
