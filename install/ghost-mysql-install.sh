#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: fabrice1236 (original Ghost script) | LeeDH (MySQL 8.4)
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://ghost.org/ | Github: https://github.com/TryGhost/Ghost

# shellcheck disable=SC1091
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  git \
  libjemalloc2 \
  sudo
msg_ok "Installed Dependencies"

MYSQL_VERSION="8.4" setup_mysql
# setup_mysql falls back to MariaDB when MySQL fails; Ghost needs MySQL 8.
if ! mysqld --version 2>/dev/null | grep -qi 'mysql community'; then
  msg_error "MySQL 8.4 was not installed (setup_mysql fell back to MariaDB)."
  exit 1
fi

msg_info "Restricting MySQL to loopback"
mkdir -p /etc/mysql/mysql.conf.d
cat >/etc/mysql/mysql.conf.d/zz-ghost-local.cnf <<'EOF'
[mysqld]
bind-address = 127.0.0.1,::1
mysqlx-bind-address = 127.0.0.1
EOF
systemctl restart mysql
msg_ok "Restricted MySQL to loopback"

MYSQL_DB_NAME="ghost" MYSQL_DB_USER="ghost" setup_mysql_db
NODE_VERSION="22" NODE_MODULE="pnpm" setup_nodejs

msg_info "Installing Ghost CLI"
$STD npm install ghost-cli@latest pnpm@latest -g
msg_ok "Installed Ghost CLI"

msg_info "Installing Ghost"
$STD adduser --disabled-password --gecos "Ghost user" ghost-user
mkdir -p /var/www/ghost
chown -R ghost-user:ghost-user /var/www/ghost
chmod 775 /var/www/ghost
# ghost-cli uses sudo for systemd setup; allowed only while installing.
echo "ghost-user ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/zz-ghost-cli
chmod 440 /etc/sudoers.d/zz-ghost-cli
# Ghost admin rejects requests whose origin differs from the configured url,
# so use the container IP. Change it later for a domain: ghost config url <url>
GHOST_URL="http://$(hostname -I | awk '{print $1}'):2368"
# shellcheck disable=SC2016  # $1..$4 expand in the inner shell, not here
$STD sudo -u ghost-user -H bash -c 'cd /var/www/ghost && ghost install \
  --db=mysql --dbhost=localhost --dbuser="$1" --dbpass="$2" --dbname="$3" \
  --url="$4" --ip 0.0.0.0 \
  --no-prompt --no-setup-nginx --no-setup-ssl --no-setup-mysql --enable --start' \
  _ "$MYSQL_DB_USER" "$MYSQL_DB_PASS" "$MYSQL_DB_NAME" "$GHOST_URL"
rm -f /etc/sudoers.d/zz-ghost-cli
msg_ok "Installed Ghost"

motd_ssh
customize
cleanup_lxc
