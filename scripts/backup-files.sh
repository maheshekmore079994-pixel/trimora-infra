#!/usr/bin/env bash
# Archives the parts of an application that are not in Git: storage/app (uploads, app-made backups), .env,
# and public/uploads if present. Code comes back from the repository; the database from backup-database.sh.
#
#   sudo ./scripts/backup-files.sh <app>|all [--keep-days N]

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

TARGET="${1:-}"; shift || true
KEEP="$TRIMORA_FILE_BACKUP_KEEP_DAYS"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --keep-days) KEEP="$2"; shift 2 ;;
        -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done
require_root "$TARGET"
[[ -n "$TARGET" ]] || die "usage: backup-files.sh <app>|all"
require_cmd tar gzip
[[ "$KEEP" =~ ^[0-9]+$ && "$KEEP" -ge 1 ]] || die "--keep-days must be a positive number"

backup_one() {
    local app="$1" dir="$TRIMORA_APPS_DIR/$1" out="$TRIMORA_BACKUP_DIR/files/$1" file tmp paths=()
    [[ -d "$dir" ]] || { warn "$app: $dir does not exist, skipped"; return 0; }
    [[ -d "$dir/storage/app" ]] && paths+=("storage/app")
    [[ -f "$dir/.env" ]] && paths+=(".env")
    [[ -d "$dir/public/uploads" ]] && paths+=("public/uploads")
    [[ "${#paths[@]}" -gt 0 ]] || { warn "$app: nothing to archive (no storage/app, .env or public/uploads)"; return 0; }
    install -d -m 700 "$out"
    file="$out/$app-files-$(timestamp).tar.gz"; tmp="$file.part"
    info "$app: archiving ${paths[*]}"
    # Laravel's framework cache/sessions/views and the app's own backup zips are excluded (regenerable or already a backup).
    # tar exits 1 (not 2) when a live file changed while being read (uploads in progress); that archive is still usable.
    rc=0; tar -C "$dir" --exclude='storage/app/backups' --exclude='storage/framework' --exclude='storage/logs' --warning=no-file-changed \
        -czf "$tmp" "${paths[@]}" || rc=$?
    [[ "$rc" -le 1 ]] || { rm -f "$tmp"; die "$app: tar failed (exit $rc)"; }
    gzip -t "$tmp" && tar -tzf "$tmp" >/dev/null || { rm -f "$tmp"; die "$app: archive is corrupt"; }
    mv "$tmp" "$file"; chmod 600 "$file"
    ok "$app: $file ($(du -h "$file" | cut -f1))"
    find "$out" -name "$app-files-*.tar.gz" -mtime "+$KEEP" -print -delete | sed 's/^/   pruned /'
}

if [[ "$TARGET" == "all" ]]; then
    shopt -s nullglob
    for d in "$TRIMORA_APPS_DIR"/*/; do backup_one "$(basename "$d")"; done
else
    require_app_name "$TARGET"
    backup_one "$TARGET"
fi
