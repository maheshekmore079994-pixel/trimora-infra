#!/usr/bin/env bash
# Installs the nginx site and (for Laravel apps) the dedicated PHP-FPM pool for one application, from the
# descriptor in apps/<app>.conf. Validates with `nginx -t` before reloading; on failure the previous config
# stays active. Run again after changing the templates or the descriptor.
#
#   sudo ./scripts/setup-nginx-app.sh <app>

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

APP="${1:-}"
[[ "${2:-}" =~ ^(-h|--help)$ || "$APP" =~ ^(-h|--help)$ ]] && { sed -n '2,7p' "$0"; exit 0; }
require_root "$APP"
load_app_conf "$APP"
require_cmd nginx

SITE="/etc/nginx/sites-available/$APP_NAME.conf"
ENABLED="/etc/nginx/sites-enabled/$APP_NAME.conf"
[[ -d "$APP_DIR/public" ]] || warn "$APP_DIR/public does not exist yet (deploy first); nginx will answer 404 until it does"

if [[ "$APP_TYPE" == "static" ]]; then
    TEMPLATE="$CONFIG_DIR/nginx/static-react.conf.template"
else
    TEMPLATE="$CONFIG_DIR/nginx/laravel-app.conf.template"
    POOL="/etc/php/$APP_PHP_VERSION/fpm/pool.d/$APP_NAME.conf"
    [[ -d "/etc/php/$APP_PHP_VERSION/fpm" ]] || die "PHP $APP_PHP_VERSION is not installed (bootstrap-server.sh --php $APP_PHP_VERSION)"
    info "PHP-FPM pool for $APP_NAME (PHP $APP_PHP_VERSION)"
    render_template "$CONFIG_DIR/php/fpm-pool.conf.template" "$POOL" \
        "APP_NAME=$APP_NAME" "APP_DIR=$APP_DIR" "PHP_VERSION=$APP_PHP_VERSION" "WEB_USER=$TRIMORA_WEB_USER" "APP_UPLOAD_MAX=$APP_UPLOAD_MAX"
    chmod 644 "$POOL"
    if "php-fpm$APP_PHP_VERSION" -t >/tmp/fpm-t.log 2>&1; then
        systemctl reload-or-restart "php$APP_PHP_VERSION-fpm"
        ok "pool installed, php$APP_PHP_VERSION-fpm reloaded"
    else
        rm -f "$POOL"
        die "php-fpm rejected the pool config: $(tail -n 3 /tmp/fpm-t.log)"
    fi
fi

info "nginx site for $APP_DOMAIN"
# Keep a certbot-managed site intact: if the live file already has an SSL block, only refresh the template when
# asked (certbot rewrites the file; re-rendering would drop the 443 block).
if [[ -f "$SITE" ]] && grep -q "listen 443" "$SITE" && [[ "${FORCE_RENDER:-no}" != "yes" ]]; then
    warn "$SITE already carries the certbot HTTPS block; not re-rendered (set FORCE_RENDER=yes to overwrite, then run setup-ssl.sh again)"
else
    TMP="$(mktemp)"
    render_template "$TEMPLATE" "$TMP" \
        "APP_NAME=$APP_NAME" "APP_DIR=$APP_DIR" "APP_DOMAIN=$APP_DOMAIN" "PHP_VERSION=$APP_PHP_VERSION" "APP_UPLOAD_MAX=$APP_UPLOAD_MAX"
    install -m 644 "$TMP" "$SITE"; rm -f "$TMP"
fi
ln -sfn "$SITE" "$ENABLED"

if nginx -t >/tmp/nginx-t.log 2>&1; then
    systemctl reload nginx
    ok "nginx reloaded; http://$APP_DOMAIN -> $APP_DIR/public"
else
    rm -f "$ENABLED"
    nginx -t >/dev/null 2>&1 && systemctl reload nginx || true
    die "nginx -t failed, site disabled again: $(tail -n 3 /tmp/nginx-t.log)"
fi

echo "Next: point DNS for $APP_DOMAIN at this VM, then sudo $REPO_ROOT/scripts/setup-ssl.sh $APP_NAME --email you@example.com"
