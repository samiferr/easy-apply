#!/usr/bin/env bash
# Removes Easy Apply from the VPS: the reverse of deploy.sh and preflight.sh.
#
#   sudo bash uninstall.sh --dry-run    # print what would be removed, change nothing
#   sudo bash uninstall.sh              # back up to /root, then remove
#
# Options:
#   --dry-run            show every action without doing it
#   --no-backup          keep NO copy of the database, uploads or .env
#   --flush-redis        empty Redis databases 0 and 1. Only if no other app on
#                        this server uses them.
#   --remove-deploy-key  delete the "github-actions-easy-apply" SSH key from
#                        every authorized_keys. Only if nothing else uses it.
#
# Disable the "Deploy to VPS" workflow FIRST (disable-pipeline.sh), or the next
# push to main installs everything again.
#
# Deliberately left alone, because other sites on the server may use them:
# nginx, Redis, PostgreSQL, certbot and every other package, /var/www/certbot,
# the deploy user and the firewall rules.
set -euo pipefail

APP_DIR="/var/www/easy-apply"
SITE_NAME="easy-apply"
UNITS=(
    easy-apply-housekeeping.timer
    easy-apply-housekeeping.service
    gunicorn-easy-apply.service
    celery-easy-apply.service
)
DEPLOY_KEY_COMMENT="github-actions-easy-apply"

DRY_RUN=false
BACKUP=true
FLUSH_REDIS=false
REMOVE_DEPLOY_KEY=false
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --no-backup) BACKUP=false ;;
        --flush-redis) FLUSH_REDIS=true ;;
        --remove-deploy-key) REMOVE_DEPLOY_KEY=true ;;
        *) echo "Unknown option: $arg" >&2; exit 1 ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo "Run this as root (sudo bash $0)." >&2
    exit 1
fi

# The script may have been started from inside the directory it deletes.
cd /

run() {
    if $DRY_RUN; then
        echo "  would run: $*"
    else
        "$@"
    fi
}

env_value() {
    [ -f "$APP_DIR/.env" ] || return 0
    sed -n "s/^$1=//p" "$APP_DIR/.env" | head -n1
}

# ---- Read what we need before anything is deleted --------------------------

DATABASE_URL="$(env_value DATABASE_URL)"
export DATABASE_URL

# Split the URL with Python so percent-encoded characters are decoded. It is
# passed through the environment so the password never shows in `ps`.
db_part() {
    python3 -I - "$1" <<'PY'
import os
import sys
from urllib.parse import parse_qs, unquote, urlsplit

url = urlsplit(os.environ.get("DATABASE_URL", ""))
print({
    "host": url.hostname or "",
    "port": str(url.port or ""),
    "user": unquote(url.username or ""),
    "password": unquote(url.password or ""),
    "name": unquote(url.path.lstrip("/")),
    "sslmode": parse_qs(url.query).get("sslmode", [""])[0],
}[sys.argv[1]])
PY
}

DB_HOST="$(db_part host)"
DB_PORT="$(db_part port)"
DB_USER="$(db_part user)"
DB_NAME="$(db_part name)"
if [ -z "$DATABASE_URL" ]; then
    # No .env: assume what `preflight.sh --with-postgres` creates.
    DB_HOST="127.0.0.1"
    DB_USER="easy_apply"
    DB_NAME="easy_apply"
fi
DB_PORT="${DB_PORT:-5432}"
case "$DB_HOST" in
    ""|localhost|127.0.0.1|::1) DB_IS_LOCAL=true ;;
    *) DB_IS_LOCAL=false ;;
esac
# These go into SQL and command arguments, so accept plain identifiers only.
for value in "$DB_NAME" "$DB_USER"; do
    if ! [[ "$value" =~ ^[A-Za-z0-9_-]+$ ]]; then
        echo "Unexpected database or role name '$value' in $APP_DIR/.env. Stopping." >&2
        exit 1
    fi
done
case "$DB_NAME" in
    postgres|template0|template1)
        echo "Refusing to drop the system database '$DB_NAME'." >&2
        exit 1
        ;;
esac

CERT_NAME=""
if [ -f "/etc/nginx/sites-available/$SITE_NAME" ]; then
    CERT_NAME="$(sed -n 's|.*ssl_certificate  *.*/etc/letsencrypt/live/\([^/]*\)/.*|\1|p' \
        "/etc/nginx/sites-available/$SITE_NAME" | head -n1)"
fi
if [ -z "$CERT_NAME" ]; then
    CERT_NAME="$(env_value ALLOWED_HOSTS | cut -d, -f1)"
fi

# ---- Confirm ---------------------------------------------------------------

echo "About to remove Easy Apply from $(hostname):"
echo "  services     ${UNITS[*]}"
echo "  nginx site   $SITE_NAME"
echo "  certificate  ${CERT_NAME:-none found}"
if $DB_IS_LOCAL; then
    echo "  database     $DB_NAME and role $DB_USER (local, port $DB_PORT)"
else
    echo "  database     $DB_NAME on $DB_HOST is NOT dropped (remote server)"
fi
echo "  files        $APP_DIR (code, venv, .env, uploaded resumes, DB dumps)"
if $BACKUP; then
    echo "  backup       saved under /root first"
else
    echo "  backup       NONE. Users' data cannot be recovered afterwards."
fi

if ! $DRY_RUN; then
    read -r -p "Type 'delete easy-apply' to continue: " answer </dev/tty
    if [ "$answer" != "delete easy-apply" ]; then
        echo "Nothing was changed."
        exit 1
    fi
fi

# ---- Stop the app ----------------------------------------------------------

echo "==> Stopping services (the worker may take up to 2 minutes)"
for unit in "${UNITS[@]}"; do
    if [ -f "/etc/systemd/system/$unit" ]; then
        run systemctl disable --now "$unit"
    fi
done

# ---- Back up ---------------------------------------------------------------

BACKUP_DIR=""
if $BACKUP; then
    BACKUP_DIR="/root/easy-apply-final-backup-$(date -u +%Y%m%dT%H%M%SZ)"
    echo "==> Backing up to $BACKUP_DIR"
    if $DRY_RUN; then
        echo "  would save: database dump, media/, .env, backups/"
    else
        umask 077
        mkdir -p "$BACKUP_DIR"
        if [ -n "$DATABASE_URL" ]; then
            PGHOST="$DB_HOST" PGPORT="$DB_PORT" PGUSER="$DB_USER" PGDATABASE="$DB_NAME"
            PGPASSWORD="$(db_part password)"
            export PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD
            # libpq rejects an empty sslmode, so set it only when the URL has one.
            sslmode="$(db_part sslmode)"
            if [ -n "$sslmode" ]; then
                export PGSSLMODE="$sslmode"
            fi
            if ! pg_dump --format=custom --no-owner --file "$BACKUP_DIR/database.dump"; then
                rm -f "$BACKUP_DIR/database.dump"
                echo "pg_dump failed, so nothing has been deleted. The services are stopped;" >&2
                echo "fix the database access and run this again, or pass --no-backup." >&2
                exit 1
            fi
        elif command -v psql >/dev/null && sudo -u postgres psql --port "$DB_PORT" -tAc \
            "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'" 2>/dev/null | grep -q 1; then
            echo "Database $DB_NAME exists but $APP_DIR/.env is missing, so it cannot be" >&2
            echo "backed up. Nothing has been deleted. Pass --no-backup to drop it anyway." >&2
            exit 1
        fi
        for item in .env media backups; do
            if [ -e "$APP_DIR/$item" ]; then
                cp -a "$APP_DIR/$item" "$BACKUP_DIR/"
            fi
        done
    fi
fi

# ---- Remove ----------------------------------------------------------------

echo "==> Removing systemd units"
for unit in "${UNITS[@]}"; do
    run rm -f "/etc/systemd/system/$unit"
done
run systemctl daemon-reload
run systemctl reset-failed

echo "==> Removing the nginx site"
run rm -f "/etc/nginx/sites-enabled/$SITE_NAME" "/etc/nginx/sites-available/$SITE_NAME"
if command -v nginx >/dev/null; then
    if $DRY_RUN; then
        echo "  would run: nginx -t && systemctl reload nginx"
    elif nginx -t; then
        systemctl reload nginx
    else
        echo "WARNING: nginx -t fails; nginx was not reloaded. Check the other sites." >&2
    fi
fi

echo "==> Removing the TLS certificate"
if [ -n "$CERT_NAME" ] && [ -d "/etc/letsencrypt/live/$CERT_NAME" ]; then
    others="$(grep -rlF "/etc/letsencrypt/live/$CERT_NAME/" /etc/nginx 2>/dev/null \
        | grep -v "/$SITE_NAME\$" || true)"
    if [ -n "$others" ]; then
        echo "Keeping certificate $CERT_NAME, still used by:"
        echo "$others"
    else
        run certbot delete --cert-name "$CERT_NAME" --non-interactive
    fi
else
    echo "No certificate to remove."
fi

echo "==> Removing the database"
if $DB_IS_LOCAL && command -v psql >/dev/null; then
    run sudo -u postgres dropdb --port "$DB_PORT" --if-exists --force "$DB_NAME"
    if [ "$DB_USER" != "postgres" ]; then
        run sudo -u postgres dropuser --port "$DB_PORT" --if-exists "$DB_USER" \
            || echo "WARNING: role $DB_USER was kept; it still owns something else." >&2
    fi
else
    echo "Delete database '$DB_NAME' in your provider's console (host: $DB_HOST)."
fi

if $FLUSH_REDIS; then
    echo "==> Emptying Redis databases 0 and 1"
    run redis-cli -n 0 flushdb
    run redis-cli -n 1 flushdb
fi

echo "==> Removing application files"
run rm -rf "$APP_DIR" /tmp/ea-preflight

if $REMOVE_DEPLOY_KEY; then
    echo "==> Removing the deploy SSH key"
    for keys in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
        if [ -f "$keys" ] && grep -q " $DEPLOY_KEY_COMMENT\$" "$keys"; then
            run sed -i "/ $DEPLOY_KEY_COMMENT\$/d" "$keys"
        fi
    done
fi

# ---- Check -----------------------------------------------------------------

if $DRY_RUN; then
    echo
    echo "Dry run only. Nothing was changed."
    exit 0
fi

echo "==> Checking for leftovers"
leftovers=0
for path in "$APP_DIR" "/etc/nginx/sites-available/$SITE_NAME" \
            "/etc/nginx/sites-enabled/$SITE_NAME" "${UNITS[@]/#//etc/systemd/system/}"; do
    if [ -e "$path" ] || [ -L "$path" ]; then
        echo "  still present: $path"
        leftovers=1
    fi
done
if command -v ss >/dev/null && ss -tln | grep -q ':8005 '; then
    echo "  something still listens on port 8005"
    leftovers=1
fi
if [ "$leftovers" -eq 0 ]; then
    echo "Easy Apply is removed."
fi
if [ -n "$BACKUP_DIR" ]; then
    echo
    echo "Backup: $BACKUP_DIR"
    echo "It holds personal data and secrets. Copy it off the server if you need it,"
    echo "then delete it:  rm -rf $BACKUP_DIR"
fi
