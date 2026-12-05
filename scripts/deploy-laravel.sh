#!/usr/bin/env bash
# Deploys (first time) or updates a Laravel application described in apps/<app>.conf:
#   clone or fetch the branch, composer install --no-dev, npm ci && npm run build (if APP_VITE=yes),
#   write .env on the first deploy from .env.example + the generated DB credentials, key:generate,
#   migrate --force, cache config/routes/views/events, fix permissions, restart queue workers, scheduler cron.
# The site is put in maintenance mode only around the migration step, and brought back even on failure.
#
#   sudo ./scripts/deploy-laravel.sh <app> [--no-build] [--no-migrate] [--ref <branch|tag|sha>]

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

APP="${1:-}"; shift || true
BUILD=yes; MIGRATE=yes; REF=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-build) BUILD=no; shift ;;
        --no-migrate) MIGRATE=no; shift ;;
        --ref) REF="$2"; shift 2 ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done
require_root "$APP"
load_app_conf "$APP"
[[ "$APP_TYPE" != "static" ]] || die "$APP is a static app: use deploy-react.sh"
require_cmd git composer "php$APP_PHP_VERSION"
PHP="php$APP_PHP_VERSION"
REF="${REF:-$APP_BRANCH}"
CRED_FILE="$TRIMORA_SECRETS_DIR/$APP_NAME.db"
START=$(date +%s)

# ------------------------------------------------------------------ code
if [[ ! -d "$APP_DIR/.git" ]]; then
    info "First deploy: cloning $APP_REPO ($REF) into $APP_DIR"
    install -d -m 755 -o "$TRIMORA_WEB_USER" -g "$TRIMORA_WEB_USER" "$APP_DIR"
    # Clone, then check out: --branch would accept only branches and tags, not a commit sha.
    as_web_user "$TRIMORA_APPS_DIR" "git clone --quiet '$APP_REPO' '$APP_DIR' && cd '$APP_DIR' && git checkout --quiet '$REF'"
    FIRST=yes
else
    info "Updating $APP_NAME to $REF"
    as_web_user "$APP_DIR" "git fetch --quiet --tags origin && git checkout --quiet '$REF' && (git symbolic-ref -q HEAD >/dev/null && git pull --quiet --ff-only origin '$REF' || true)"
    FIRST=no
fi
# The permission step below makes every file 644 (artisan included); without this git would report tracked
# executables as modified and refuse the next checkout.
as_web_user "$APP_DIR" "git config core.fileMode false"
COMMIT="$(as_web_user "$APP_DIR" "git rev-parse --short HEAD")"
ok "at commit $COMMIT"

# ------------------------------------------------------------------ dependencies and build
info "composer install (no dev packages, optimised autoloader)"
as_web_user "$APP_DIR" "$PHP /usr/local/bin/composer install --no-dev --no-interaction --prefer-dist --optimize-autoloader --no-progress 2>&1 | tail -n 3"

if [[ "$BUILD" == "yes" && "$APP_VITE" == "yes" ]]; then
    [[ -f "$APP_DIR/package.json" ]] || die "APP_VITE=yes but $APP_DIR has no package.json"
    require_cmd npm
    info "npm ci && npm run build (Node is a build tool only; nothing keeps running)"
    # Dev dependencies are needed for the build itself; the node_modules folder is not served.
    as_web_user "$APP_DIR" "npm ci --no-audit --no-fund --loglevel=error && npm run build --silent 2>&1 | tail -n 3"
fi

# ------------------------------------------------------------------ .env on first deploy
if [[ ! -f "$APP_DIR/.env" ]]; then
    info "Writing $APP_DIR/.env from .env.example + generated database credentials"
    [[ -f "$CRED_FILE" ]] || die "no database credentials: run setup-database.sh $APP_NAME first"
    [[ -f "$APP_DIR/.env.example" ]] || die "$APP_DIR/.env.example missing; cannot write a first .env"
    # shellcheck disable=SC1090
    source "$CRED_FILE"
    umask 027
    cp "$APP_DIR/.env.example" "$APP_DIR/.env"
    set_env() { # set_env KEY value — replace or append, quoting nothing (values are plain tokens)
        if grep -q "^$1=" "$APP_DIR/.env"; then sed -i "s|^$1=.*|$1=$2|" "$APP_DIR/.env"; else printf '%s=%s\n' "$1" "$2" >> "$APP_DIR/.env"; fi
    }
    set_env APP_ENV production
    set_env APP_DEBUG false
    set_env APP_URL "https://$APP_DOMAIN"
    set_env APP_KEY ""
    set_env LOG_CHANNEL daily
    set_env LOG_LEVEL warning
    set_env DB_CONNECTION mysql
    set_env DB_HOST 127.0.0.1
    set_env DB_PORT 3306
    set_env DB_DATABASE "$DB_DATABASE"
    set_env DB_USERNAME "$DB_USERNAME"
    set_env DB_PASSWORD "$DB_PASSWORD"
    set_env SESSION_DRIVER database
    set_env SESSION_SECURE_COOKIE true
    set_env CACHE_STORE database
    set_env QUEUE_CONNECTION "$([[ "$APP_QUEUE_WORKERS" -gt 0 ]] && echo database || echo sync)"
    set_env REDIS_HOST 127.0.0.1
    grep -q '^SANCTUM_STATEFUL_DOMAINS=' "$APP_DIR/.env.example" && set_env SANCTUM_STATEFUL_DOMAINS "$APP_DOMAIN"
    chown "$TRIMORA_WEB_USER:$TRIMORA_WEB_USER" "$APP_DIR/.env"; chmod 640 "$APP_DIR/.env"
    warn "Review $APP_DIR/.env for app-specific keys (mail, third-party services) before going live."
fi
grep -q '^APP_KEY=base64:' "$APP_DIR/.env" || { info "Generating APP_KEY"; as_web_user "$APP_DIR" "$PHP artisan key:generate --force --no-interaction >/dev/null"; }

# ------------------------------------------------------------------ permissions
info "Permissions: code read-only for the web user except storage/ and bootstrap/cache/"
chown -R "$TRIMORA_WEB_USER:$TRIMORA_WEB_USER" "$APP_DIR"
find "$APP_DIR" -type d -not -path '*/node_modules/*' -exec chmod 755 {} +
find "$APP_DIR" -type f -not -path '*/node_modules/*' -exec chmod 644 {} +
chmod 640 "$APP_DIR/.env"
install -d -m 775 -o "$TRIMORA_WEB_USER" -g "$TRIMORA_WEB_USER" "$APP_DIR/storage/framework/"{cache,sessions,views} "$APP_DIR/storage/logs" "$APP_DIR/bootstrap/cache"
chmod -R u+rwX,g+rwX "$APP_DIR/storage" "$APP_DIR/bootstrap/cache"
# Writable but not executable: the web user can never run anything it uploaded.
find "$APP_DIR/storage" -type f -exec chmod 664 {} +

# ------------------------------------------------------------------ migrate (short maintenance window)
if [[ "$MIGRATE" == "yes" ]]; then
    if [[ "$FIRST" == "no" ]]; then
        as_web_user "$APP_DIR" "$PHP artisan down --retry=15 --secret=trimora-deploy >/dev/null" || true
        trap 'as_web_user "$APP_DIR" "$PHP artisan up >/dev/null" || true' EXIT
    fi
    info "Migrations"
    as_web_user "$APP_DIR" "$PHP artisan migrate --force --no-interaction 2>&1 | tail -n 5"
fi

info "Caches (config, routes, views, events)"
as_web_user "$APP_DIR" "$PHP artisan optimize:clear >/dev/null && $PHP artisan config:cache >/dev/null && $PHP artisan route:cache >/dev/null && $PHP artisan view:cache >/dev/null && ($PHP artisan event:cache >/dev/null 2>&1 || true)"
as_web_user "$APP_DIR" "$PHP artisan storage:link >/dev/null 2>&1" || true

if [[ "$FIRST" == "no" && "$MIGRATE" == "yes" ]]; then
    as_web_user "$APP_DIR" "$PHP artisan up >/dev/null"; trap - EXIT
fi

# ------------------------------------------------------------------ scheduler and workers
CRON="/etc/cron.d/trimora-$APP_NAME"
if [[ "$APP_SCHEDULER" == "yes" ]]; then
    cat > "$CRON" <<EOF
# Laravel scheduler for $APP_NAME (trimora-infra deploy-laravel.sh)
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
* * * * * $TRIMORA_WEB_USER cd $APP_DIR && /usr/bin/$PHP artisan schedule:run --no-interaction >> $TRIMORA_LOG_DIR/$APP_NAME-schedule.log 2>&1
EOF
    chmod 644 "$CRON"
    touch "$TRIMORA_LOG_DIR/$APP_NAME-schedule.log"; chown "$TRIMORA_WEB_USER:adm" "$TRIMORA_LOG_DIR/$APP_NAME-schedule.log"
else
    rm -f "$CRON"
fi
if [[ "$APP_QUEUE_WORKERS" -gt 0 ]]; then
    "$REPO_ROOT/scripts/setup-supervisor.sh" "$APP_NAME" >/dev/null
    as_web_user "$APP_DIR" "$PHP artisan queue:restart >/dev/null" || true
fi

# PHP-FPM keeps opcache per pool; reloading the pool drops stale compiled files after a code change.
systemctl reload "php$APP_PHP_VERSION-fpm" 2>/dev/null || true

ok "$APP_NAME deployed ($COMMIT) in $(( $(date +%s) - START ))s"
if [[ "$FIRST" == "yes" ]]; then
    echo "Next: sudo $REPO_ROOT/scripts/setup-nginx-app.sh $APP_NAME   then   sudo $REPO_ROOT/scripts/setup-ssl.sh $APP_NAME --email you@example.com"
fi
