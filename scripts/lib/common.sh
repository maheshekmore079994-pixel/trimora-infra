#!/usr/bin/env bash
# Shared helpers for every trimora-infra script. Source it; do not run it.
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
#
# Conventions: every script runs as root (sudo), prints what it does, and stops at the first error.

# shellcheck disable=SC2034  # variables here are used by the scripts that source this file
set -euo pipefail

# ---------------------------------------------------------------- paths and defaults (override with env vars)
TRIMORA_APPS_DIR="${TRIMORA_APPS_DIR:-/var/www/apps}"
TRIMORA_SECRETS_DIR="${TRIMORA_SECRETS_DIR:-/root/.trimora}"      # generated DB passwords, mode 600
TRIMORA_BACKUP_DIR="${TRIMORA_BACKUP_DIR:-/var/backups/trimora}"
TRIMORA_LOG_DIR="${TRIMORA_LOG_DIR:-/var/log/trimora}"
TRIMORA_WEB_USER="${TRIMORA_WEB_USER:-www-data}"
TRIMORA_PHP_VERSION="${TRIMORA_PHP_VERSION:-8.3}"                  # 8.4 also works with the same scripts
TRIMORA_DB_BACKUP_KEEP_DAYS="${TRIMORA_DB_BACKUP_KEEP_DAYS:-14}"
TRIMORA_FILE_BACKUP_KEEP_DAYS="${TRIMORA_FILE_BACKUP_KEEP_DAYS:-7}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONFIG_DIR="$REPO_ROOT/config"
APPS_CONF_DIR="$REPO_ROOT/apps"

# ---------------------------------------------------------------- output
if [[ -t 1 ]]; then
    _c_info=$'\e[1;34m'; _c_ok=$'\e[1;32m'; _c_warn=$'\e[1;33m'; _c_err=$'\e[1;31m'; _c_off=$'\e[0m'
else
    _c_info=''; _c_ok=''; _c_warn=''; _c_err=''; _c_off=''
fi
info() { printf '%s==>%s %s\n' "$_c_info" "$_c_off" "$*"; }
ok()   { printf '%s ok %s %s\n' "$_c_ok" "$_c_off" "$*"; }
warn() { printf '%swarn%s %s\n' "$_c_warn" "$_c_off" "$*" >&2; }
die()  { printf '%serror%s %s\n' "$_c_err" "$_c_off" "$*" >&2; exit 1; }

# ---------------------------------------------------------------- guards
require_root() {
    [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "run as root: sudo $0 $*"
}

require_cmd() {
    local c
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || die "missing command: $c (run bootstrap-server.sh first)"
    done
}

# App names become directory names, database names, MySQL users, systemd/supervisor program names and
# nginx site names, so they are kept to a safe alphabet.
require_app_name() {
    local name="${1:-}"
    [[ -n "$name" ]] || die "an application name is required (lowercase letters, digits, hyphen; e.g. aushvan)"
    [[ "$name" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "invalid application name '$name': use [a-z][a-z0-9-]{1,30}"
}

require_domain() {
    local d="${1:-}"
    [[ -n "$d" ]] || die "a domain is required (e.g. aushvan.example.com)"
    [[ "$d" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] || die "invalid domain '$d'"
}

# ---------------------------------------------------------------- app descriptors (apps/<name>.conf)
# Loads APP_* variables for one application. Missing optional keys get defaults.
load_app_conf() {
    local name="$1" file="$APPS_CONF_DIR/$1.conf"
    require_app_name "$name"
    [[ -f "$file" ]] || die "no descriptor for '$name': copy apps/example.conf to apps/$name.conf and fill it in"
    # Only KEY=value lines are accepted, so a descriptor can never run code.
    if grep -Ev '^[[:space:]]*(#|$|[A-Z_]+=[A-Za-z0-9@:/._%+=-]*$)' "$file" >/dev/null; then
        die "apps/$name.conf has a line that is not KEY=value (values may hold letters, digits and @:/._%+=- only; no spaces)"
    fi
    # shellcheck disable=SC1090
    source "$file"
    APP_NAME="$name"
    APP_TYPE="${APP_TYPE:-laravel}"                     # laravel | laravel-api | static
    APP_BRANCH="${APP_BRANCH:-main}"
    APP_VITE="${APP_VITE:-yes}"                         # run npm ci && npm run build during deploy
    APP_QUEUE_WORKERS="${APP_QUEUE_WORKERS:-0}"         # 0 = no supervisor worker (QUEUE_CONNECTION=sync)
    APP_QUEUE_NAME="${APP_QUEUE_NAME:-default}"
    APP_SCHEDULER="${APP_SCHEDULER:-yes}"               # install the per-minute schedule:run cron
    APP_PHP_VERSION="${APP_PHP_VERSION:-$TRIMORA_PHP_VERSION}"
    APP_UPLOAD_MAX="${APP_UPLOAD_MAX:-20M}"
    APP_DIR="$TRIMORA_APPS_DIR/$name"
    [[ -n "${APP_REPO:-}" ]] || die "apps/$name.conf: APP_REPO is required"
    [[ -n "${APP_DOMAIN:-}" ]] || die "apps/$name.conf: APP_DOMAIN is required"
    require_domain "$APP_DOMAIN"
    case "$APP_TYPE" in laravel|laravel-api|static) ;; *) die "apps/$name.conf: APP_TYPE must be laravel, laravel-api or static" ;; esac
}

# ---------------------------------------------------------------- templates
# render_template <template> <destination> KEY=value ...
# Replaces every {{KEY}} in the template. Fails if a placeholder is left unreplaced, so a typo cannot
# reach nginx or supervisor as literal braces.
render_template() {
    local tpl="$1" dest="$2"; shift 2
    [[ -f "$tpl" ]] || die "template not found: $tpl"
    local content kv key val
    content="$(cat "$tpl")"
    for kv in "$@"; do
        key="${kv%%=*}"; val="${kv#*=}"
        content="${content//\{\{$key\}\}/"$val"}"   # quoted replacement: literal even with bash 5.2's patsub_replacement
    done
    if [[ "$content" =~ \{\{[A-Z_]+\}\} ]]; then
        die "template $tpl still has an unfilled placeholder: ${BASH_REMATCH[0]}"
    fi
    # Create the folder only when missing: install -d on an existing folder would reset its mode (and fail on /tmp).
    [[ -d "$(dirname "$dest")" ]] || install -d -m 755 "$(dirname "$dest")"
    printf '%s\n' "$content" > "$dest"
}

# ---------------------------------------------------------------- misc
random_password() {
    # 32 characters from a URL-safe alphabet; no quotes or shell metacharacters, so it is safe inside .env and SQL.
    # Finite input first: `tr < /dev/urandom | head` leaves tr killed by SIGPIPE, which pipefail turns into a failure.
    head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 32
}

timestamp() { date +%Y%m%d-%H%M%S; }

# Runs a command as the web user inside the app directory (composer, artisan, npm).
as_web_user() {
    local dir="$1"; shift
    sudo -u "$TRIMORA_WEB_USER" -H env HOME="/var/www" COMPOSER_HOME="/var/www/.composer" npm_config_cache="/var/www/.npm" bash -o errexit -o pipefail -c "cd '$dir' && $*"
}

# Detects whether the given service is enabled, without failing the script.
service_active() { systemctl is-active --quiet "$1" 2>/dev/null; }
