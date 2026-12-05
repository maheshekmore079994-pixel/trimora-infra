#!/usr/bin/env bash
# Local validation: runs without a VM, on Linux, macOS or Git Bash on Windows. Used by CI (.github/workflows).
#   bash -n on every script, shellcheck when installed, app descriptors parse, every template renders with no
#   placeholder left, the rendered nginx/php/supervisor files look sane, cron and sshd files have no CRLF.
# It does NOT prove nginx -t / sshd -t / mysql — those need the real binaries on the VM (docs say so).

set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
fail=0
red()   { printf '\e[1;31mFAIL\e[0m %s\n' "$*"; fail=1; }
pass()  { printf '\e[1;32mpass\e[0m %s\n' "$*"; }

echo "== shell syntax"
for f in scripts/*.sh scripts/lib/*.sh; do
    if bash -n "$f"; then pass "$f"; else red "$f: syntax error"; fi
done

echo "== shellcheck"
if command -v shellcheck >/dev/null; then
    if shellcheck -x -S warning scripts/*.sh scripts/lib/common.sh; then pass "shellcheck clean (warning level)"; else red "shellcheck findings"; fi
else
    echo "skip: shellcheck not installed (apt install shellcheck / winget install koalaman.shellcheck)"
fi

echo "== line endings (LF only: cron, sshd and sh reject CRLF)"
if grep -rlI $'\r' scripts config apps 2>/dev/null; then red "CRLF line endings found above"; else pass "no CRLF"; fi

echo "== executable bits"
for f in scripts/*.sh; do
    if git ls-files -s "$f" 2>/dev/null | grep -q '^100755'; then pass "$f is +x in git"; else red "$f is not executable in git (git update-index --chmod=+x $f)"; fi
done

echo "== app descriptors"
for f in apps/*.conf; do
    if grep -Ev '^\s*(#|$|[A-Z_]+=[^;&|$`]*$)' "$f" >/dev/null; then red "$f: a line is not KEY=value"; else pass "$f: KEY=value only"; fi
    for key in APP_REPO APP_DOMAIN; do grep -q "^$key=" "$f" || red "$f: $key missing"; done
done

echo "== templates render without leftovers"
# shellcheck source=scripts/lib/common.sh
# shellcheck disable=SC2034
TRIMORA_SECRETS_DIR=/tmp/x source scripts/lib/common.sh
tmp="$(mktemp -d)"
render_template config/nginx/laravel-app.conf.template "$tmp/laravel.conf" APP_NAME=demo APP_DIR=/var/www/apps/demo APP_DOMAIN=demo.example.com PHP_VERSION=8.3 APP_UPLOAD_MAX=20M && pass "nginx laravel template"
render_template config/nginx/static-react.conf.template "$tmp/static.conf" APP_NAME=demo APP_DIR=/var/www/apps/demo APP_DOMAIN=demo.example.com PHP_VERSION=8.3 APP_UPLOAD_MAX=20M && pass "nginx static template"
render_template config/php/fpm-pool.conf.template "$tmp/pool.conf" APP_NAME=demo APP_DIR=/var/www/apps/demo PHP_VERSION=8.3 WEB_USER=www-data APP_UPLOAD_MAX=20M && pass "php-fpm pool template"
render_template config/supervisor/laravel-worker.conf.template "$tmp/worker.conf" APP_NAME=demo APP_DIR=/var/www/apps/demo PHP_VERSION=8.3 WEB_USER=www-data QUEUE_NAME=default WORKERS=2 && pass "supervisor template"
render_template config/sshd/99-trimora.conf "$tmp/sshd.conf" ADMIN_USER=ubuntu && pass "sshd template"
# A placeholder typo must be caught:
if (render_template config/sshd/99-trimora.conf "$tmp/bad.conf" WRONG=x) 2>/dev/null; then red "render_template accepted an unfilled placeholder"; else pass "render_template rejects unfilled placeholders"; fi

echo "== rendered-file consistency"
grep -q 'fastcgi_pass unix:/run/php/php8.3-fpm-demo.sock' "$tmp/laravel.conf" && grep -q 'listen = /run/php/php8.3-fpm-demo.sock' "$tmp/pool.conf" \
    && pass "nginx and php-fpm agree on the socket path" || red "socket path mismatch between nginx and php-fpm templates"
grep -q 'include snippets/trimora-security-headers.conf' "$tmp/laravel.conf" && [[ -f config/nginx/snippets/trimora-security-headers.conf ]] && pass "security snippet exists" || red "security snippet missing"
for zone in trimora_general trimora_login; do
    grep -q "zone=$zone" "$tmp/laravel.conf" && grep -q "zone=$zone:" config/nginx/conf.d/trimora-ratelimit.conf && pass "rate-limit zone $zone defined" || red "zone $zone used but not defined"
done
# Every curly-brace block in the rendered nginx files is balanced.
for f in "$tmp/laravel.conf" "$tmp/static.conf"; do
    o="$(tr -cd '{' < "$f" | wc -c)"; c="$(tr -cd '}' < "$f" | wc -c)"
    [[ "$o" -eq "$c" ]] && pass "$(basename "$f"): braces balanced ($o)" || red "$(basename "$f"): unbalanced braces"
done
grep -q '^\[demo\]' "$tmp/pool.conf" && grep -q '^user = www-data' "$tmp/pool.conf" && pass "pool header and user" || red "pool file malformed"
grep -q '^\[program:demo-worker\]' "$tmp/worker.conf" && grep -q '^numprocs=2' "$tmp/worker.conf" && pass "supervisor program" || red "supervisor file malformed"
grep -q '^AllowUsers ubuntu$' "$tmp/sshd.conf" && pass "sshd AllowUsers" || red "sshd AllowUsers not rendered"

echo "== scripts reference files that exist"
for ref in $(grep -ho '\$CONFIG_DIR/[A-Za-z0-9_./-]*' scripts/*.sh | sed 's|\$CONFIG_DIR/||' | sort -u); do
    [[ -e "config/$ref" ]] && pass "config/$ref" || red "scripts reference config/$ref, which does not exist"
done
for s in $(grep -ho '\$REPO_ROOT/scripts/[a-z-]*\.sh' scripts/*.sh | sed 's|\$REPO_ROOT/||' | sort -u); do
    [[ -f "$s" ]] && pass "$s referenced and present" || red "$s referenced but missing"
done

echo "== docs mention every script"
for s in scripts/*.sh; do
    n="$(basename "$s")"; [[ "$n" == validate.sh ]] && continue
    grep -rq "$n" README.md docs/ && pass "$n documented" || red "$n is not mentioned in README.md or docs/"
done

rm -rf "$tmp"
if [[ "$fail" -eq 0 ]]; then echo; echo "ALL LOCAL CHECKS PASSED"; else echo; echo "SOME CHECKS FAILED"; exit 1; fi
