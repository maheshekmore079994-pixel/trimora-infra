#!/usr/bin/env bash
# Restores one application's database from a dump made by backup-database.sh. Takes a safety dump of the
# current database first, puts the app in maintenance mode, loads the file, and brings the app back.
#
#   sudo ./scripts/restore-database.sh <app> <dump.sql.gz> --yes
#
# --yes is required: this replaces every table in the application's database.

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

APP="${1:-}"; FILE="${2:-}"; CONFIRM="${3:-}"
[[ "$APP" =~ ^(-h|--help)$ ]] && { sed -n '2,8p' "$0"; exit 0; }
require_root "$APP"
require_app_name "$APP"
[[ -f "$FILE" ]] || die "dump file not found: $FILE"
[[ "$CONFIRM" == "--yes" ]] || die "add --yes to confirm replacing the '$APP' database with $FILE"
require_cmd mysql gzip
CRED="$TRIMORA_SECRETS_DIR/$APP.db"; [[ -f "$CRED" ]] || die "no credentials for $APP in $CRED"
# shellcheck disable=SC1090
source "$CRED"
gzip -t "$FILE" || die "$FILE is not a valid gzip file"
zcat "$FILE" | tail -n 5 | grep -q "Dump completed" || die "$FILE is not a complete mysqldump (no 'Dump completed' marker)"

info "Safety dump of the current database"
"$REPO_ROOT/scripts/backup-database.sh" "$APP" >/dev/null && ok "saved under $TRIMORA_BACKUP_DIR/db/$APP/"

APP_DIR="$TRIMORA_APPS_DIR/$APP"
PHP="$(ls /usr/bin/php8.* 2>/dev/null | sort -V | tail -n 1)"
down() { [[ -f "$APP_DIR/artisan" && -n "$PHP" ]] && as_web_user "$APP_DIR" "$PHP artisan down >/dev/null" || true; }
up()   { [[ -f "$APP_DIR/artisan" && -n "$PHP" ]] && as_web_user "$APP_DIR" "$PHP artisan up >/dev/null" || true; }
down; trap up EXIT

info "Dropping and recreating tables from $FILE"
# The app user may DROP/CREATE inside its own database, so no root is needed. Foreign keys off during load.
{
    echo "SET FOREIGN_KEY_CHECKS=0;"
    MYSQL_PWD="$DB_PASSWORD" mysql -h 127.0.0.1 -u "$DB_USERNAME" -N -e "SELECT CONCAT('DROP TABLE IF EXISTS \`', table_name, '\`;') FROM information_schema.tables WHERE table_schema='$DB_DATABASE';" "$DB_DATABASE"
    zcat "$FILE"
    echo "SET FOREIGN_KEY_CHECKS=1;"
} | MYSQL_PWD="$DB_PASSWORD" mysql -h 127.0.0.1 -u "$DB_USERNAME" "$DB_DATABASE"

COUNT="$(MYSQL_PWD="$DB_PASSWORD" mysql -h 127.0.0.1 -u "$DB_USERNAME" -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$DB_DATABASE';")"
[[ -f "$APP_DIR/artisan" && -n "$PHP" ]] && as_web_user "$APP_DIR" "$PHP artisan optimize:clear >/dev/null" || true
ok "restored $COUNT tables into $DB_DATABASE"
