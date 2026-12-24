#!/usr/bin/env bash
# Shared Postgres for the apps on this server (safe to re-run).
#   scp -r server ubuntu@<host>:/tmp/ && ssh ubuntu@<host> 'sudo bash /tmp/server/postgres/setup.sh'
#
# Postgres runs on the host, not in Docker. It listens on localhost and on the
# Docker bridge (172.17.0.1), never on the public interface; containers reach it
# as host.docker.internal (add `extra_hosts: ["host.docker.internal:host-gateway"]`
# to the app's compose.yaml). Each app gets its own role and database with the
# same name, and a role can only log in to its own database (pg_hba "sameuser").
#
# Tools it installs (all root only):
#   pg-newdb <name>                 create a role + database; the connection
#                                   string goes to /etc/appdb/<name>.url
#   pg-import <app> <db> [VAR]      copy an app's current database (VAR in
#                                   /opt/apps/<app>/.env, default DATABASE_URL,
#                                   e.g. Neon) into the local database <db>
#   pg-backup                       dump every app database to
#                                   /var/backups/postgres (nightly timer, 14 days kept)
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

step "Install Postgres"
export DEBIAN_FRONTEND=noninteractive
apt-get install -y -qq postgresql >/dev/null
ver=$(ls /etc/postgresql | sort -V | tail -1)
conf=/etc/postgresql/$ver/main
echo "Postgres $ver"

step "Settings for a small shared box (2 GB RAM)"
install -m 644 "$here/apps.conf" "$conf/conf.d/apps.conf"

step "Let app containers in: password logins, each role to its own database only"
marker="# apps in Docker containers (infra/server/postgres)"
if ! grep -qF "$marker" "$conf/pg_hba.conf"; then
  cat >>"$conf/pg_hba.conf" <<HBA

$marker
host    sameuser    all    172.16.0.0/12    scram-sha-256
host    sameuser    all    192.168.0.0/16   scram-sha-256
HBA
fi

step "Start after Docker, so the bridge address exists to listen on"
install -d /etc/systemd/system/postgresql@.service.d
cat >/etc/systemd/system/postgresql@.service.d/after-docker.conf <<'UNIT'
[Unit]
After=docker.service
Wants=docker.service
UNIT
systemctl daemon-reload

step "Firewall: Postgres only from Docker networks (the AWS security group keeps 5432 closed too)"
if ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow from 172.16.0.0/12 to any port 5432 proto tcp comment 'postgres from containers' >/dev/null
  ufw allow from 192.168.0.0/16 to any port 5432 proto tcp comment 'postgres from containers' >/dev/null
fi

step "Tools and nightly backups"
install -m 700 "$here/pg-newdb" "$here/pg-import" "$here/pg-backup" /usr/local/sbin/
install -d -m 700 /etc/appdb
install -d -m 700 -o postgres -g postgres /var/backups/postgres
install -m 644 "$here/pg-backup.service" "$here/pg-backup.timer" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now pg-backup.timer >/dev/null

systemctl restart "postgresql@$ver-main"
systemctl is-active --quiet "postgresql@$ver-main" && echo "Postgres is running"
ss -ltn | grep ':5432 ' || true
