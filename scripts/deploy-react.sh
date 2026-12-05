#!/usr/bin/env bash
# Builds a separate React (Vite) frontend and publishes the static files for nginx under <app>/public.
# Before using this, read docs/NEW_APP_DEPLOYMENT.md "Static React": Cloudflare Pages hosts such a build for
# free with a global CDN and no VM memory; this script is for frontends that must live on the VM.
#
#   sudo ./scripts/deploy-react.sh <app> [--ref <branch|tag|sha>] [--api-url https://api.example.com]
#
# --api-url is exported as VITE_API_URL for the build (the usual way a Vite app learns its backend address).

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

APP="${1:-}"; shift || true
REF=""; API_URL=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ref) REF="$2"; shift 2 ;;
        --api-url) API_URL="$2"; shift 2 ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done
require_root "$APP"
load_app_conf "$APP"
[[ "$APP_TYPE" == "static" ]] || die "$APP is not APP_TYPE=static"
require_cmd git npm node
REF="${REF:-$APP_BRANCH}"
SRC="$APP_DIR/source"
OUT="$APP_DIR/public"

if [[ ! -d "$SRC/.git" ]]; then
    info "First deploy: cloning $APP_REPO ($REF)"
    install -d -m 755 -o "$TRIMORA_WEB_USER" -g "$TRIMORA_WEB_USER" "$APP_DIR"
    as_web_user "$APP_DIR" "git clone --quiet --branch '$REF' '$APP_REPO' '$SRC'"
else
    info "Updating source to $REF"
    as_web_user "$SRC" "git fetch --quiet --tags origin && git checkout --quiet '$REF' && (git symbolic-ref -q HEAD >/dev/null && git pull --quiet --ff-only origin '$REF' || true)"
fi
COMMIT="$(as_web_user "$SRC" "git rev-parse --short HEAD")"

info "npm ci && npm run build"
as_web_user "$SRC" "${API_URL:+VITE_API_URL='$API_URL' }npm ci --no-audit --no-fund --loglevel=error && ${API_URL:+VITE_API_URL='$API_URL' }npm run build --silent 2>&1 | tail -n 3"
DIST="$SRC/dist"; [[ -d "$DIST" ]] || DIST="$SRC/build"
[[ -f "$DIST/index.html" ]] || die "no build output (expected $SRC/dist/index.html)"

# Atomic swap: build into a new folder, then rename, so visitors never see a half-copied site.
NEW="$APP_DIR/public.new"; OLD="$APP_DIR/public.old"
rm -rf "$NEW" "$OLD"
cp -a "$DIST" "$NEW"
chown -R "$TRIMORA_WEB_USER:$TRIMORA_WEB_USER" "$NEW"
find "$NEW" -type d -exec chmod 755 {} +; find "$NEW" -type f -exec chmod 644 {} +
[[ -d "$OUT" ]] && mv "$OUT" "$OLD"
mv "$NEW" "$OUT"
rm -rf "$OLD"

ok "$APP_NAME ($COMMIT) published to $OUT — $(find "$OUT" -type f | wc -l) files"
[[ -f "/etc/nginx/sites-enabled/$APP_NAME.conf" ]] || echo "Next: sudo $REPO_ROOT/scripts/setup-nginx-app.sh $APP_NAME"
