# community-scripts-ProxmoxVE-custom
#proxmox #ghost #mysql #community-scripts

> Not an official community-scripts repository. Personal scripts laid out like community-scripts/ProxmoxVE.
> Provided as is, without support.

## Apps

| App | Script | Notes |
|---|---|---|
| Ghost (MySQL 8.4) | `ct/ghost-mysql.sh` | See below |

## Ghost (MySQL 8.4)

community-scripts/ProxmoxVE removed its Ghost script on 2026-06-24 (#15377, removed because of MariaDB issues; the project chose not to support MySQL for one app). This is a rebuild with the same layout. It differs from the original in three ways.

| | Original script | This repository |
|---|---|---|
| Database | MariaDB | MySQL 8.4 (Ghost supports only MySQL 8 in production) |
| `update` | Upgrades ghost-cli only | Upgrades ghost-cli, then Ghost itself with `ghost update` |
| Existing LXCs | — | Migrates LXCs built with the original MariaDB script to MySQL 8.4 |

### Layout

Same paths as community-scripts. The shared engine (`build.func` and friends) is loaded from upstream `community-scripts/core`.

```
ct/ghost-mysql.sh                Creates the LXC; update_script (update, MariaDB migration)
ct/headers/ghost-mysql           Banner shown when the script runs
install/ghost-mysql-install.sh   In-container install: MySQL 8.4, Node 22, pnpm, ghost-cli, Ghost
```

The app slug is `ghost-mysql`. The slug `ghost` is marked as deleted in the community-scripts catalog, and `update` refuses to run for it.

### New install

On the PVE host shell:

```bash
COMMUNITY_SCRIPTS_URL=https://raw.githubusercontent.com/honey720/community-scripts-ProxmoxVE-custom/main \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/honey720/community-scripts-ProxmoxVE-custom/main/ct/ghost-mysql.sh)"
```

- To run Ghost-CLI commands, first set a password for the ghost-user by running `sudo passwd ghost-user`. Then, switch to the ghost-user with `sudo -su ghost-user`.
- After install, the container's `/usr/bin/update` points at this repository.
- MySQL listens on 127.0.0.1 and ::1 only.
- Ghost's site URL is `http://<container IP>:2368`. To serve it on a domain: `sudo -u ghost-user -H bash -c 'cd /var/www/ghost && ghost config url https://<domain>'`, then `systemctl restart ghost_localhost`.
- amd64 only. The official MySQL apt repository does not ship arm64 packages.

### Moving an existing Ghost LXC to this repository

For LXCs built with the original community-scripts Ghost script, or any LXC with Ghost installed by ghost-cli in `/var/www/ghost`.

1. Take a snapshot on the PVE host.
   ```bash
   pct snapshot <CTID> pre-ghost-mysql
   ```
2. Replace the container's `/usr/bin/update`. `<TAG>` is a tag of this repository (for example `v1.0.0`). Pinning a tag means new commits do not run in the container until you move the tag in this file.
   ```bash
   pct exec <CTID> -- bash -c 'cat > /usr/bin/update <<"EOF"
   #!/usr/bin/env bash
   export SCRIPT_SLUG="ghost-mysql"
   export UPDATE_SCRIPT_NAME="ghost-mysql"
   export COMMUNITY_SCRIPTS_URL="https://raw.githubusercontent.com/honey720/community-scripts-ProxmoxVE-custom/<TAG>"
   export COMMUNITY_SCRIPTS_CORE_URL="https://raw.githubusercontent.com/community-scripts/core/main"
   export COMMUNITY_SCRIPTS_WEBSITE_URL="https://community-scripts.org"
   _cs_helper="$(curl -fsSL --connect-timeout 10 "${COMMUNITY_SCRIPTS_CORE_URL}/misc/update.sh" 2>/dev/null)"
   if [[ -n "$_cs_helper" ]]; then
     bash -c "$_cs_helper"
   else
     bash -c "$(curl -fsSL "${COMMUNITY_SCRIPTS_URL}/ct/${UPDATE_SCRIPT_NAME}.sh")"
   fi
   EOF
   chmod +x /usr/bin/update'
   ```
3. Run `update` from the container console.
   - If the database is MariaDB, it is migrated to MySQL 8.4 first (see below). A Yes/No dialog lists the changes and defaults to Cancel. Without a terminal (bulk updater) nothing is changed.
   - Ghost is then upgraded to the latest release of the same major version.

From then on, when the community-scripts bulk updater runs `update` in this container, it runs the script from this repository.

### What `update` does

1. Checks that a Ghost install exists (`/var/www/ghost/config.production.json`).
2. Migrates MariaDB to MySQL 8.4 if MariaDB is installed.
3. Upgrades Node.js to the latest release of major 22. Ghost raises its minimum Node.js patch level between minor releases (6.79 needs 22.23.5 or later).
4. Upgrades ghost-cli and pnpm. Ghost 6.79 pins pnpm 12, which needs a global pnpm of 11.10 or later; with an older pnpm, ghost-cli's checks stop the update.
5. Compares the installed Ghost version with the latest on npm.
   - Same version: stops.
   - Different major version: does not upgrade, prints the manual command.
   - Same major version: runs `ghost update --no-prompt` as the owner of the install directory.
6. Checks that `http://127.0.0.1:2368/` answers 200, 301 or 302.

ghost-cli refuses to run as root and calls sudo. Passwordless sudo is granted through `/etc/sudoers.d/zz-ghost-cli` only while ghost-cli runs, and removed afterwards.

### MariaDB → MySQL 8.4 migration

1. Reads the database name, user and password from `config.production.json`. Stops if the user is `root`.
2. Stops the Ghost service.
3. Dumps the database with `mariadb-dump` → `/root/ghost-migrate-<time>/mariadb.sql`
4. Converts the dump for MySQL → `mysql.sql`
   - Removes the sandbox-mode line that MariaDB 11 writes at the top of dumps.
   - Converts every utf8mb4 collation (`utf8mb4_uca1400_*` from MariaDB 11, `utf8mb4_unicode_ci`) to `utf8mb4_general_ci`, which both databases have.
5. Moves the data to `/var/lib/mysql.mariadb-<time>` and copies the configuration to `/etc/mysql.mariadb-<time>`, then purges MariaDB, Galera and `mysql-common` without prompts (the "remove all MariaDB databases?" question is pre-answered No). `mysql-common` is shared with MySQL; leaving it while `/etc/mysql` is removed breaks the MySQL install.
6. Installs MySQL 8.4 and stops if the engine is not MySQL (the shared `setup_mysql` falls back to MariaDB when MySQL fails). Binds MySQL to loopback and runs `SET PERSIST default_collation_for_utf8mb4 = utf8mb4_general_ci`. Ghost creates tables with a charset but no collation, so without this MySQL gives new tables `utf8mb4_0900_ai_ci` and foreign keys to the migrated `general_ci` tables fail. The variable can only be set at runtime; MySQL refuses to start if it is put in a `.cnf` file.
7. Recreates the database and user with the same name and password, then loads `mysql.sql`. Ghost's configuration is not changed.
8. Starts Ghost and checks that it answers.

After step 4 the script writes `/root/.ghost-mysql-migration` (the work directory). If the run is interrupted, running `update` again resumes from step 5 and removes the file when Ghost answers. Installing MySQL 8.4 takes several minutes; do not interrupt it.

If something goes wrong, roll back to the snapshot from step 1.

```bash
pct rollback <CTID> pre-ghost-mysql
```

### Maintenance

| Item | When to change it |
|---|---|
| `NODE_VERSION` | When Ghost changes its supported Node.js major |
| `MYSQL_VERSION` | When moving to a new MySQL LTS |
| Major upgrades | Run manually when Ghost releases a new major version |
| Upstream engine functions | When a renamed function in `community-scripts/core` breaks the script |

## Credits

- Original script: community-scripts/ProxmoxVE `ct/ghost.sh`, `install/ghost-install.sh` (author fabrice1236, MIT)
- Shared engine: community-scripts/core
