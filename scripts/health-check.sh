#!/usr/bin/env bash
# One-screen health report for the VM and every deployed application: services, disk, memory, swap, each
# app's HTTP answer, certificate days left, scheduler freshness, last backup age, fail2ban bans.
# Exit code 0 when everything is fine, 1 when something needs attention (so cron can mail/log it).
#
#   sudo ./scripts/health-check.sh [--quiet]     (--quiet prints only problems; used by the hourly cron)

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

QUIET=no; [[ "${1:-}" == "--quiet" ]] && QUIET=yes
[[ "${1:-}" =~ ^(-h|--help)$ ]] && { sed -n '2,7p' "$0"; exit 0; }
require_root "$@"
PROBLEMS=0
say()  { [[ "$QUIET" == "no" ]] && printf '  %-34s %s\n' "$1" "$2" || true; }
# shellcheck disable=SC2154  # colours come from lib/common.sh
bad()  { printf '  %-34s %s!!%s %s\n' "$1" "$_c_err" "$_c_off" "$2"; PROBLEMS=$((PROBLEMS+1)); }

[[ "$QUIET" == "no" ]] && info "Host $(hostname) — $(date '+%F %T %Z')"
for svc in nginx mysql redis-server supervisor fail2ban cron; do
    if service_active "$svc"; then say "$svc" "active"; else bad "$svc" "NOT running"; fi
done
for fpm in /usr/sbin/php-fpm8.*; do
    [[ -x "$fpm" ]] || continue
    v="${fpm##*php-fpm}"
    if service_active "php$v-fpm"; then say "php$v-fpm" "active"; else bad "php$v-fpm" "NOT running"; fi
done

DISK_PCT="$(df --output=pcent / | tail -n 1 | tr -dc '0-9')"
DISK_FREE="$(df -h / | awk 'NR==2 {print $4}')"
if [[ "$DISK_PCT" -ge 90 ]]; then bad "disk /" "${DISK_PCT}% used, $DISK_FREE free"; else say "disk /" "${DISK_PCT}% used, $DISK_FREE free"; fi
MEM_PCT="$(free | awk '/Mem:/ {printf "%d", $3/$2*100}')"
if [[ "$MEM_PCT" -ge 92 ]]; then bad "memory" "${MEM_PCT}% used"; else say "memory" "${MEM_PCT}% used, $(free -h | awk '/Mem:/ {print $7}') available"; fi
SWAP_TOTAL="$(free -m | awk '/Swap:/ {print $2}')"
if [[ "$SWAP_TOTAL" -eq 0 ]]; then say "swap" "none (fine on 12 GB; add 2 GB on a 1 GB AWS instance — docs/AWS.md)"; else say "swap" "$(free -h | awk '/Swap:/ {print $3" of "$2}')"; fi
LOAD="$(cut -d' ' -f1-3 /proc/loadavg)"; say "load (1/5/15 min)" "$LOAD on $(nproc) CPU"

if command -v ufw >/dev/null; then
    if ufw status | grep -q "Status: active"; then say "ufw" "active: $(ufw status | awk '/ALLOW/ {print $1}' | sort -u | tr '\n' ' ')"; else bad "ufw" "INACTIVE"; fi
fi
if command -v fail2ban-client >/dev/null && service_active fail2ban; then
    say "fail2ban bans (sshd)" "$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/ {gsub(/ /,"",$2); print $2}')"
fi
# MySQL and Redis must only listen on loopback.
if ss -ltn 2>/dev/null | awk '{print $4}' | grep -E ':(3306|6379)$' | grep -vqE '^(127\.0\.0\.1|\[::1\]):'; then
    bad "db/redis exposure" "3306 or 6379 listening on a non-loopback address"
else
    say "db/redis exposure" "loopback only"
fi

shopt -s nullglob
for conf in "$APPS_CONF_DIR"/*.conf; do
    app="$(basename "$conf" .conf)"; [[ "$app" == "example" ]] && continue
    ( # subshell: load_app_conf sets globals. It exits with its own problem count, added to the total below.
        PROBLEMS=0
        load_app_conf "$app" 2>/dev/null || { bad "$app" "descriptor invalid"; exit "$PROBLEMS"; }
        [[ "$QUIET" == "no" ]] && echo "  -- $app ($APP_DOMAIN)"
        [[ -d "$APP_DIR" ]] || { say "$app deploy" "not deployed yet"; exit "$PROBLEMS"; }
        # HTTP through nginx on this VM with the right Host header (works before DNS exists).
        code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: $APP_DOMAIN" "https://127.0.0.1/" || true)"
        [[ "$code" =~ ^(000|4(04|26)|5..)$ ]] && code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: $APP_DOMAIN" "http://127.0.0.1/" || true)"
        if [[ "$code" =~ ^(200|301|302)$ ]]; then say "$app http" "$code"; else bad "$app http" "answered $code"; fi
        cert="/etc/letsencrypt/live/$APP_DOMAIN/cert.pem"
        if [[ -f "$cert" ]]; then
            exp="$(date -d "$(openssl x509 -enddate -noout -in "$cert" | cut -d= -f2)" +%s)"; days=$(( (exp - $(date +%s)) / 86400 ))
            if [[ "$days" -lt 14 ]]; then bad "$app certificate" "$days days left"; else say "$app certificate" "$days days left"; fi
        else
            say "$app certificate" "none (setup-ssl.sh)"
        fi
        if [[ "$APP_SCHEDULER" == "yes" && -f "/etc/cron.d/trimora-$app" ]]; then
            log="$TRIMORA_LOG_DIR/$app-schedule.log"
            if [[ -f "$log" ]]; then
                age=$(( ($(date +%s) - $(stat -c %Y "$log")) / 60 ))
                # schedule:run writes only when a task ran; 'No scheduled commands' lines are not logged by default, so
                # a quiet log is normal; flag only a very old cron.d file with no log at all.
                say "$app scheduler" "cron installed, log touched ${age} min ago"
            else
                bad "$app scheduler" "cron installed but never logged"
            fi
        fi
        if [[ -f "$APP_DIR/artisan" && -f "$APP_DIR/storage/framework/down" ]]; then bad "$app maintenance" "site is DOWN (artisan up)"; fi
        last="$(ls -t "$TRIMORA_BACKUP_DIR/db/$app/"*.sql.gz 2>/dev/null | head -n 1 || true)"
        if [[ -n "$last" ]]; then
            h=$(( ($(date +%s) - $(stat -c %Y "$last")) / 3600 ))
            if [[ "$h" -gt 30 ]]; then bad "$app db backup" "last one ${h}h ago"; else say "$app db backup" "${h}h ago, $(du -h "$last" | cut -f1)"; fi
        else
            [[ -f "$TRIMORA_SECRETS_DIR/$app.db" ]] && bad "$app db backup" "none yet" || true
        fi
        if [[ "$APP_QUEUE_WORKERS" -gt 0 ]]; then
            running="$(supervisorctl status "$app-worker:*" 2>/dev/null | grep -c RUNNING || true)"
            if [[ "$running" -eq "$APP_QUEUE_WORKERS" ]]; then say "$app workers" "$running running"; else bad "$app workers" "$running of $APP_QUEUE_WORKERS running"; fi
        fi
        # Fresh errors in the Laravel log in the last hour
        recent="$(find "$APP_DIR/storage/logs" -name '*.log' -mmin -60 2>/dev/null | head -n 1)"
        if [[ -n "$recent" ]] && grep -q "\.ERROR\|\.CRITICAL\|\.EMERGENCY" "$recent"; then
            bad "$app laravel log" "errors in the last hour: $(grep -c '\.ERROR\|\.CRITICAL\|\.EMERGENCY' "$recent") (see $recent)"
        fi
        exit "$PROBLEMS"
    ) && app_problems=0 || app_problems=$?
    PROBLEMS=$((PROBLEMS + app_problems))
done

if [[ "$PROBLEMS" -gt 0 ]]; then
    printf '%s%d problem(s)%s on %s at %s\n' "$_c_err" "$PROBLEMS" "$_c_off" "$(hostname)" "$(date '+%F %T')"
    exit 1
fi
[[ "$QUIET" == "no" ]] && ok "all checks passed"
exit 0
