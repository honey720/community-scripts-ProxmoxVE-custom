#!/usr/bin/env bash
# Scripts root: this repository. Set before build.func loads so install/ and
# the generated /usr/bin/update point here instead of community-scripts/ProxmoxVE.
export COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/honey720/community-scripts-ProxmoxVE-custom/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: fabrice1236 (original Ghost script) | LeeDH (MySQL 8.4, update, MariaDB migration)
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://ghost.org/ | Github: https://github.com/TryGhost/Ghost

APP="Ghost-MySQL"
var_tags="${var_tags:-cms;blog}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-no}"
var_unprivileged="${var_unprivileged:-1}"

# The engine reads banners only from community-scripts/core, which has none for
# ghost-mysql. Read this repository's ct/headers/ghost-mysql instead.
# Menus call header_info many times, so download once.
_ghost_header=""
header_info() {
  [[ -n "$_ghost_header" ]] || _ghost_header="$(curl -fsSL --connect-timeout 5 "${COMMUNITY_SCRIPTS_URL}/ct/headers/ghost-mysql" 2>/dev/null)" || _ghost_header=""
  _cs_clear 2>/dev/null || clear
  if [[ -n "$_ghost_header" ]]; then
    echo "$_ghost_header"
  else
    echo "${_CS_FALLBACK_HEADER:-Community Scripts}"
    echo "  ${APP:-}"
  fi
}

header_info "$APP"
variables
color
catch_errors

GHOST_DIR="${GHOST_DIR:-/var/www/ghost}"
GHOST_SUDOERS="/etc/sudoers.d/zz-ghost-cli"
MYSQL_LOCAL_CNF="/etc/mysql/mysql.conf.d/zz-ghost-local.cnf"
# Holds the work directory of a MariaDB -> MySQL migration until it completes.
MIGRATION_MARKER="/root/.ghost-mysql-migration"

# Owner of the Ghost install directory; ghost-cli refuses to run as root.
ghost_owner() {
  stat -c '%U' "$GHOST_DIR"
}

# Runs ghost-cli as the install owner. ghost-cli calls sudo for systemd and
# permission checks, so passwordless sudo is granted only for this call.
ghost_cli() {
  local owner rc=0
  owner="$(ghost_owner)"
  echo "${owner} ALL=(ALL) NOPASSWD:ALL" >"$GHOST_SUDOERS"
  chmod 440 "$GHOST_SUDOERS"
  sudo -u "$owner" -H bash -c 'cd "$1" && shift && ghost "$@"' _ "$GHOST_DIR" "$@" || rc=$?
  rm -f "$GHOST_SUDOERS"
  return "$rc"
}

ghost_service() {
  systemctl list-unit-files 'ghost_*' --no-legend 2>/dev/null | awk 'NR==1 {print $1}'
}

ghost_version() {
  node -p "require('${GHOST_DIR}/current/package.json').version" 2>/dev/null
}

# Prints one field of database.connection from config.production.json.
ghost_db_field() {
  node -p "(require('${GHOST_DIR}/config.production.json').database.connection || {})['$1'] || ''"
}

# Ghost answers 200, or 301/302 when the request host differs from its url.
ghost_health() {
  local i code
  for i in $(seq 1 30); do
    code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:2368/ 2>/dev/null || true)"
    [[ "$code" =~ ^(200|301|302)$ ]] && return 0
    sleep 2
  done
  return 1
}

# MySQL listens on loopback only (IPv4 and IPv6; Ghost may connect over ::1).
mysql_bind_local() {
  mkdir -p "$(dirname "$MYSQL_LOCAL_CNF")"
  cat >"$MYSQL_LOCAL_CNF" <<'EOF'
[mysqld]
bind-address = 127.0.0.1,::1
mysqlx-bind-address = 127.0.0.1
EOF
  systemctl restart mysql
}

# setup_mysql falls back to MariaDB when MySQL fails to install; stop there
# instead of restoring into the wrong engine.
require_mysql() {
  if is_mariadb || ! mysqld --version 2>/dev/null | grep -qi 'mysql community'; then
    msg_error "MySQL 8.4 was not installed. Restore the PVE snapshot; the MariaDB data is kept in /var/lib/mysql.mariadb-*."
    exit 1
  fi
}

is_mariadb() {
  command -v mariadbd >/dev/null 2>&1 || mysqld --version 2>/dev/null | grep -qi mariadb
}

sql_escape() {
  local s="${1//\\/\\\\}"
  printf '%s' "${s//\'/\'\'}"
}

# Moves an install made by the removed community-scripts Ghost script
# (MariaDB) to MySQL 8.4, the only database Ghost supports in production.
migrate_mariadb_to_mysql() {
  msg_warn "MariaDB detected. Ghost supports MySQL 8 only; the database must be migrated before updating."
  # Unattended runs (bulk updater, no terminal) change nothing.
  if [[ ! -r /dev/tty ]] || ! tty -s </dev/tty 2>/dev/null; then
    msg_error "Migration needs a terminal. Run 'update' from the container console. Nothing was changed."
    exit 0
  fi
  # Same mechanism as the engine's own prompts (ui/menu.func, pve/vm-core.func):
  # whiptail drawn directly on the terminal, outside $STD.
  # The box shrinks to fit small terminals; --scrolltext keeps the rest reachable.
  local term_rows term_cols box_h box_w
  term_rows="$(tput lines </dev/tty 2>/dev/null || echo 24)"
  term_cols="$(tput cols </dev/tty 2>/dev/null || echo 80)"
  box_h=$((term_rows - 2 < 18 ? term_rows - 2 : 18))
  box_w=$((term_cols - 4 < 64 ? term_cols - 4 : 64))
  # Scrollbar only when the box is smaller than the text; otherwise it draws over the border.
  local scroll=()
  if ((box_h < 18 || box_w < 64)); then scroll=(--scrolltext); fi
  if ! whiptail --backtitle "Proxmox VE Helper Scripts" --title "MariaDB detected" --defaultno \
    --yes-button "Migrate" --no-button "Cancel" "${scroll[@]}" --yesno \
"Ghost needs MySQL 8. This will:
  - dump the database to /root/ghost-migrate-<time>/
  - remove MariaDB and install MySQL 8.4
  - restore the dump and update Ghost

MySQL install takes minutes - do not interrupt.
If interrupted, run 'update' again to resume.

Take a snapshot first:  pct snapshot <CTID> pre-mysql" "$box_h" "$box_w"; then
    msg_error "Aborted. Nothing was changed."
    exit 0
  fi

  local db user pass ts work svc dumper
  db="$(ghost_db_field database)"
  user="$(ghost_db_field user)"
  pass="$(ghost_db_field password)"
  if [[ -z "$db" || -z "$user" || "$user" == "root" ]]; then
    msg_error "Unsupported database settings in config.production.json (database='${db}', user='${user}')."
    exit 1
  fi
  ts="$(date +%Y%m%d-%H%M%S)"
  work="/root/ghost-migrate-${ts}"
  mkdir -p "$work"
  chmod 700 "$work"
  svc="$(ghost_service)"

  msg_info "Stopping Ghost"
  [[ -n "$svc" ]] && systemctl stop "$svc"
  msg_ok "Stopped Ghost"

  msg_info "Dumping MariaDB database '${db}'"
  dumper="$(command -v mariadb-dump || command -v mysqldump)"
  "$dumper" -u root --single-transaction --routines --triggers \
    --default-character-set=utf8mb4 --skip-dump-date "$db" >"$work/mariadb.sql"
  chmod 600 "$work/mariadb.sql"
  msg_ok "Dumped to ${work}/mariadb.sql"

  # MariaDB 11 dumps open with a sandbox-mode line the mysql client rejects.
  # Every table moves to utf8mb4_general_ci: MariaDB-only uca1400 collations do
  # not exist in MySQL, and the server default below must match the old tables.
  msg_info "Converting dump for MySQL 8.4"
  sed -e '/^\/\*M!999999\\- enable the sandbox mode \*\//d' \
    -e 's/utf8mb4_uca1400_[a-z_]*/utf8mb4_general_ci/g' \
    -e 's/utf8mb4_unicode_ci/utf8mb4_general_ci/g' \
    -e 's/utf8mb3_uca1400_[a-z_]*/utf8mb3_general_ci/g' \
    "$work/mariadb.sql" >"$work/mysql.sql"
  chmod 600 "$work/mysql.sql"
  msg_ok "Converted dump"

  # From here on a rerun of `update` resumes the migration instead of
  # treating the container as a plain MySQL install.
  echo "$work" >"$MIGRATION_MARKER"
  chmod 600 "$MIGRATION_MARKER"
  finish_mysql_migration "$work"
}

# Data and config move aside before the purge, so the mariadb-server postrm
# has nothing to delete. The debconf answer and noninteractive frontend keep
# the purge from opening a dialog, which would hang an unattended update.
# mysql-common is shared with MySQL and owns /etc/mysql/my.cnf.fallback; it is
# purged together with MariaDB, otherwise MySQL's mysql-common fails to
# configure once /etc/mysql is gone.
remove_mariadb() {
  local ts="$1"
  msg_info "Removing MariaDB (data kept in /var/lib/mysql.mariadb-${ts})"
  systemctl stop mariadb 2>/dev/null || true
  if [[ -d /var/lib/mysql && ! -e "/var/lib/mysql.mariadb-${ts}" ]]; then mv /var/lib/mysql "/var/lib/mysql.mariadb-${ts}"; fi
  if [[ -d /etc/mysql && ! -e "/etc/mysql.mariadb-${ts}" ]]; then cp -a /etc/mysql "/etc/mysql.mariadb-${ts}"; fi
  echo "mariadb-server mariadb-server/postrm_remove_databases boolean false" | debconf-set-selections
  export DEBIAN_FRONTEND=noninteractive
  $STD apt-get purge -y 'mariadb-*' 'galera-*' mysql-common
  rm -rf /etc/mysql
  rm -f /etc/apt/sources.list.d/mariadb.sources /etc/apt/sources.list.d/mariadb.list
  msg_ok "Removed MariaDB"
}

mariadb_packages_installed() {
  dpkg-query -W -f='${Package} ${Status}\n' 'mariadb-*' 2>/dev/null | grep -q ' installed$'
}

# Second half of the migration: remove MariaDB, install MySQL 8.4, restore the
# converted dump and start Ghost. Safe to run again after an interruption; the
# dump drops and recreates every table.
finish_mysql_migration() {
  local work="$1" ts db user pass svc
  ts="${work##*/ghost-migrate-}"
  db="$(ghost_db_field database)"
  user="$(ghost_db_field user)"
  pass="$(ghost_db_field password)"
  svc="$(ghost_service)"
  if [[ -n "$svc" ]]; then systemctl stop "$svc" 2>/dev/null || true; fi

  if mariadb_packages_installed; then
    remove_mariadb "$ts"
  fi

  # A previous run may have been stopped while dpkg was configuring packages.
  $STD dpkg --configure -a || true

  msg_warn "Installing MySQL 8.4 takes several minutes; do not interrupt."
  MYSQL_VERSION="8.4" setup_mysql
  require_mysql
  mysql_bind_local
  # Ghost migrations create tables with a charset but no COLLATE, so MySQL uses
  # its built-in utf8mb4 default (0900_ai_ci). Foreign keys to the migrated
  # general_ci tables then fail; this makes new tables general_ci as well.
  # Runtime-only variable: it cannot go into a .cnf file.
  mysql -u root -e "SET PERSIST default_collation_for_utf8mb4 = utf8mb4_general_ci;"

  msg_info "Restoring database into MySQL 8.4"
  local e_db e_user e_pass
  e_db="${db//\`/\`\`}"
  e_user="$(sql_escape "$user")"
  e_pass="$(sql_escape "$pass")"
  mysql -u root <<EOF
CREATE DATABASE IF NOT EXISTS \`${e_db}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '${e_user}'@'%' IDENTIFIED BY '${e_pass}';
ALTER USER '${e_user}'@'%' IDENTIFIED BY '${e_pass}';
GRANT ALL ON \`${e_db}\`.* TO '${e_user}'@'%';
FLUSH PRIVILEGES;
EOF
  mysql -u root "$db" <"$work/mysql.sql"
  msg_ok "Restored database"

  msg_info "Starting Ghost"
  if [[ -n "$svc" ]]; then systemctl start "$svc"; fi
  if ! ghost_health; then
    msg_error "Ghost did not answer on :2368 after migration. Check 'journalctl -u ${svc}' or restore the PVE snapshot."
    exit 1
  fi
  rm -f "$MIGRATION_MARKER"
  msg_ok "Migrated to MySQL 8.4 (dumps: ${work}, old data: /var/lib/mysql.mariadb-${ts})"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  rm -f "$GHOST_SUDOERS"

  if [[ ! -f "${GHOST_DIR}/config.production.json" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if [[ -f "$MIGRATION_MARKER" ]]; then
    local resume_dir
    resume_dir="$(cat "$MIGRATION_MARKER")"
    if [[ ! -f "${resume_dir}/mysql.sql" ]]; then
      msg_error "Unfinished migration found, but ${resume_dir}/mysql.sql is missing. Restore the PVE snapshot."
      exit 1
    fi
    msg_warn "Resuming the unfinished MariaDB -> MySQL migration (${resume_dir})."
    finish_mysql_migration "$resume_dir"
  elif is_mariadb; then
    migrate_mariadb_to_mysql
  fi
  if ! mysqld --version 2>/dev/null | grep -qi 'mysql community'; then
    msg_error "MySQL 8.4 is not installed in this container. Ghost needs MySQL 8."
    exit 1
  fi

  # Ghost raises its minimum Node.js patch level between minor releases
  # (6.79 needs ^22.23.5). setup_nodejs upgrades within the same major and
  # refreshes the NodeSource signing key, without which apt keeps a stale index.
  NODE_VERSION="22" setup_nodejs

  msg_info "Updating Ghost-CLI"
  $STD npm install -g ghost-cli@latest
  msg_ok "Updated Ghost-CLI"

  # Ghost 6.79+ pins pnpm 12, which only pnpm 11.10+ installs; ghost-cli's
  # doctor stops the update when the global pnpm is older.
  msg_info "Updating pnpm"
  $STD npm install -g pnpm@latest
  msg_ok "Updated pnpm $(pnpm -v 2>/dev/null)"

  local current latest
  current="$(ghost_version)"
  latest="$(npm view ghost version 2>/dev/null)"
  if [[ -z "$current" || -z "$latest" ]]; then
    msg_error "Could not read Ghost versions (installed='${current}', latest='${latest}')."
    exit 1
  fi
  if [[ "$current" == "$latest" ]]; then
    msg_ok "Ghost is already at v${current}"
    exit
  fi
  if [[ "${current%%.*}" != "${latest%%.*}" ]]; then
    msg_warn "Major upgrade v${current} -> v${latest} is not run automatically."
    echo -e "${INFO}${YW}Read the Ghost upgrade notes, take a PVE snapshot, then run:${CL}"
    echo -e "${TAB}sudo -u $(ghost_owner) -H bash -c 'cd ${GHOST_DIR} && ghost update'"
    exit
  fi

  msg_info "Updating Ghost v${current} -> v${latest}"
  if ! ghost_cli update --no-prompt; then
    msg_error "ghost update failed. Restore the PVE snapshot, or run 'ghost update --rollback' in ${GHOST_DIR}."
    exit 1
  fi
  msg_ok "Updated Ghost to v$(ghost_version)"

  if ghost_health; then
    msg_ok "Ghost answers on :2368"
  else
    msg_error "Ghost does not answer on :2368. Check 'journalctl -u $(ghost_service)'."
    exit 1
  fi
  exit
}

start
build_container
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:2368${CL}"
