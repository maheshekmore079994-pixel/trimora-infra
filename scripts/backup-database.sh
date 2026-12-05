#!/usr/bin/env bash
# Dumps one application's database (or every app that has credentials) to a gzip file under
# /var/backups/trimora/db/<app>/, verifies the dump is readable and complete, and prunes old files.
# Run nightly from /etc/cron.d/trimora-backups (bootstrap-server.sh) or by hand before risky changes.
#
#   sudo ./scripts/backup-database.sh <app>|all [--keep-days N]
#
# Off-site copies: see docs/BACKUPS.md (rclone to a free object-storage bucket is the recommended, zero-cost path).

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

TARGET="${1:-}"; shift || true
KEEP="$TRIMORA_DB_BACKUP_KEEP_DAYS"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --keep-days) KEEP="$2"; shift 2 ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done
require_root "$TARGET"
[[ -n "$TARGET" ]] || die "usage: backup-database.sh <app>|all"
require_cmd mysqldump gzip
[[ "$KEEP" =~ ^[0-9]+$ && "$KEEP" -ge 1 ]] || die "--keep-days must be a positive number"

backup_one() {
    local app="$1" cred="$TRIMORA_SECRETS_DIR/$1.db" dir="$TRIMORA_BACKUP_DIR/db/$1" file tmp size tables
    [[ -f "$cred" ]] || { warn "$app: no credentials in $cred, skipped"; return 0; }
    # shellcheck disable=SC1090
    source "$cred"
    install -d -m 700 "$dir"
    file="$dir/$app-$(timestamp).sql.gz"; tmp="$file.part"
    info "$app: dumping database $DB_DATABASE"
    # --single-transaction: consistent InnoDB snapshot without locking the app out. Routines and triggers included;
    # no --events (Laravel apps have none and it would need the EVENT privilege). A failure is reported and counted,
    # never fatal, so one broken app cannot cancel the other apps' nightly backups.
    if ! MYSQL_PWD="$DB_PASSWORD" mysqldump -h 127.0.0.1 -u "$DB_USERNAME" --single-transaction --quick --routines --triggers \
            --set-gtid-purged=OFF --no-tablespaces "$DB_DATABASE" | gzip -6 > "$tmp"; then
        rm -f "$tmp"; warn "$app: mysqldump failed"; FAILED=$((FAILED+1)); return 0
    fi
    # Verify: gzip integrity and the completion marker mysqldump writes last.
    gzip -t "$tmp" || { rm -f "$tmp"; warn "$app: dump file is corrupt"; FAILED=$((FAILED+1)); return 0; }
    zcat "$tmp" | tail -n 5 | grep -q "Dump completed" || { rm -f "$tmp"; warn "$app: dump is incomplete (no 'Dump completed' marker)"; FAILED=$((FAILED+1)); return 0; }
    mv "$tmp" "$file"; chmod 600 "$file"
    size="$(du -h "$file" | cut -f1)"
    tables="$(zcat "$file" | grep -c '^CREATE TABLE' || true)"
    ok "$app: $file ($size, $tables tables)"
    find "$dir" -name "$app-*.sql.gz" -mtime "+$KEEP" -print -delete | sed 's/^/   pruned /'
}

FAILED=0
if [[ "$TARGET" == "all" ]]; then
    shopt -s nullglob
    found=0
    for c in "$TRIMORA_SECRETS_DIR"/*.db; do backup_one "$(basename "$c" .db)"; found=1; done
    [[ "$found" -eq 1 ]] || warn "no application credentials found in $TRIMORA_SECRETS_DIR; nothing to back up"
else
    require_app_name "$TARGET"
    backup_one "$TARGET"
fi
echo "disk: $(df -h "$TRIMORA_BACKUP_DIR" | awk 'NR==2 {print $4" free of "$2}')"
[[ "$FAILED" -eq 0 ]] || die "$FAILED backup(s) failed"
