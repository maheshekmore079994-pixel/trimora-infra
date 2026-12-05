#!/usr/bin/env bash
# Restores one application's database from a dump made by backup-database.sh. Takes a safety dump of the
# current database first (and stops if that fails), puts the app in maintenance mode, replaces every table
# and view, and brings the app back.
#
#   sudo ./scripts/restore-database.sh <app> <dump.sql.gz> --yes
#
# --yes is required: this replaces the whole content of the application's database.

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

APP="${1:-}"; FILE="${2:-}"; CONFIRM="${3:-}"
[[ "$APP" =~ ^(-h|--help)$ ]] && { sed -n '2,9p' "$0"; exit 0; }
require_root "$APP"
load_app_conf "$APP"
[[ -f "$FILE" ]] || die "dump file not found: $FILE"
[[ "$CONFIRM" == "--yes" ]] || die "add --yes to confirm replacing the '$APP' database with $FILE"
require_cmd mysql gzip
CRED="$TRIMORA_SECRETS_DIR/$APP.db"; [[ -f "$CRED" ]] || die "no credentials for $APP in $CRED"
# shellcheck disable=SC1090
source "$CRED"
gzip -t "$FILE" || die "$FILE is not a valid gzip file"
zcat "$FILE" | tail -n 5 | grep -q "Dump completed" || die "$FILE is not a complete mysqldump (no 'Dump completed' marker)"

info "Safety dump of the current database"
"$REPO_ROOT/scripts/backup-database.sh" "$APP" >/dev/null || die "the safety dump failed; nothing was restored"
ok "saved under $TRIMORA_BACKUP_DIR/db/$APP/"

PHP="php$APP_PHP_VERSION"
have_artisan() { [[ -f "$APP_DIR/artisan" ]] && command -v "$PHP" >/dev/null; }
down() { have_artisan && as_web_user "$APP_DIR" "$PHP artisan down >/dev/null" || true; }
up()   { have_artisan && as_web_user "$APP_DIR" "$PHP artisan up >/dev/null" || true; }
down; trap up EXIT

q() { MYSQL_PWD="$DB_PASSWORD" mysql -h 127.0.0.1 -u "$DB_USERNAME" "$@"; }

info "Dropping tables and views, then loading $FILE"
# The app user may DROP/CREATE inside its own database, so no root is needed. Foreign keys off during the load.
{
    echo "SET FOREIGN_KEY_CHECKS=0;"
    q -N -e "SELECT CONCAT('DROP VIEW IF EXISTS \`', table_name, '\`;') FROM information_schema.tables WHERE table_schema='$DB_DATABASE' AND table_type='VIEW';"
    q -N -e "SELECT CONCAT('DROP TABLE IF EXISTS \`', table_name, '\`;') FROM information_schema.tables WHERE table_schema='$DB_DATABASE' AND table_type='BASE TABLE';"
    zcat "$FILE"
    echo "SET FOREIGN_KEY_CHECKS=1;"
} | q "$DB_DATABASE"

COUNT="$(q -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$DB_DATABASE';")"
have_artisan && as_web_user "$APP_DIR" "$PHP artisan optimize:clear >/dev/null" || true
ok "restored $COUNT tables/views into $DB_DATABASE"
