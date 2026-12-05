#!/usr/bin/env bash
# Installs (or removes) the supervisor queue-worker program for one Laravel application, from apps/<app>.conf.
# APP_QUEUE_WORKERS=0 removes any existing program (an app with QUEUE_CONNECTION=sync needs no worker).
#
#   sudo ./scripts/setup-supervisor.sh <app>

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

APP="${1:-}"
[[ "$APP" =~ ^(-h|--help)$ ]] && { sed -n '2,6p' "$0"; exit 0; }
require_root "$APP"
load_app_conf "$APP"
require_cmd supervisorctl

CONF="/etc/supervisor/conf.d/$APP_NAME-worker.conf"

if [[ "$APP_TYPE" == "static" || "$APP_QUEUE_WORKERS" -eq 0 ]]; then
    if [[ -f "$CONF" ]]; then
        info "Removing queue workers for $APP_NAME (APP_QUEUE_WORKERS=0)"
        supervisorctl stop "$APP_NAME-worker:*" >/dev/null 2>&1 || true
        rm -f "$CONF"
        supervisorctl reread >/dev/null && supervisorctl update >/dev/null
    fi
    ok "$APP_NAME runs without queue workers"
    exit 0
fi

[[ "$APP_QUEUE_WORKERS" =~ ^[0-9]+$ && "$APP_QUEUE_WORKERS" -le 8 ]] || die "APP_QUEUE_WORKERS must be 0..8 on a shared VM"
[[ -f "$APP_DIR/artisan" ]] || die "$APP_DIR/artisan not found; deploy the app first"

info "Supervisor: $APP_QUEUE_WORKERS worker(s) for $APP_NAME on queue '$APP_QUEUE_NAME'"
render_template "$CONFIG_DIR/supervisor/laravel-worker.conf.template" "$CONF" \
    "APP_NAME=$APP_NAME" "APP_DIR=$APP_DIR" "PHP_VERSION=$APP_PHP_VERSION" "WEB_USER=$TRIMORA_WEB_USER" \
    "QUEUE_NAME=$APP_QUEUE_NAME" "WORKERS=$APP_QUEUE_WORKERS"
chmod 644 "$CONF"
supervisorctl reread >/dev/null
supervisorctl update >/dev/null
supervisorctl restart "$APP_NAME-worker:*" >/dev/null 2>&1 || supervisorctl start "$APP_NAME-worker:*" >/dev/null
supervisorctl status "$APP_NAME-worker:*"
ok "workers running; logs in $TRIMORA_LOG_DIR/$APP_NAME-worker.log"
