#!/usr/bin/env bash
# Turns a fresh Ubuntu 24.04 VM (Oracle A1 or AWS, same script) into a TriMora application host:
# nginx, PHP-FPM, Composer, MySQL, Node LTS, Redis, Supervisor, certbot, UFW, fail2ban, log rotation,
# backup cron, SSH hardening. Idempotent: run it again after changing a config file in this repo.
#
#   sudo ./scripts/bootstrap-server.sh [--php 8.3,8.4] [--skip-ssh-hardening] [--admin-user ubuntu]
#
# It never opens a port other than 22/80/443, never installs anything that is billed by the cloud provider,
# and reloads sshd only after `sshd -t` passes, so the session you run it from stays connected.

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

PHP_VERSIONS="$TRIMORA_PHP_VERSION"
SKIP_SSH=no
ADMIN_USER="${SUDO_USER:-ubuntu}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --php) PHP_VERSIONS="$2"; shift 2 ;;
        --skip-ssh-hardening) SKIP_SSH=yes; shift ;;
        --admin-user) ADMIN_USER="$2"; shift 2 ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

require_root "$@"
[[ -f /etc/os-release ]] && source /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "this script targets Ubuntu (found ${ID:-unknown})"
[[ "${VERSION_ID:-}" == "24.04" ]] || warn "tested on Ubuntu 24.04; you have ${VERSION_ID:-?}. Continuing."

# PHP versions named by app descriptors are installed too, so one bootstrap serves every app in apps/.
for f in "$APPS_CONF_DIR"/*.conf; do
    [[ -f "$f" && "$(basename "$f")" != example.conf ]] || continue
    v="$(sed -n 's/^APP_PHP_VERSION=\([0-9.]*\)$/\1/p' "$f")"
    [[ -n "$v" && ",$PHP_VERSIONS," != *",$v,"* ]] && PHP_VERSIONS="$PHP_VERSIONS,$v"
done

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

info "Updating apt and installing base tools"
apt-get update -q
apt-get install -y -q software-properties-common curl git unzip zip ca-certificates gnupg lsb-release \
    ufw fail2ban logrotate cron acl jq htop bind9-dnsutils openssh-client

info "Clock: Asia/Kolkata so cron times (backups, shop-hour avoidance) mean IST"
timedatectl set-timezone Asia/Kolkata 2>/dev/null || warn "could not set the timezone; cron times below are in the VM's zone ($(date +%Z))"

info "Adding the PHP PPA (ondrej/php: the standard source for PHP 8.3/8.4 on Ubuntu)"
if ! grep -rq "ondrej/php" /etc/apt/sources.list.d/ 2>/dev/null; then
    add-apt-repository -y ppa:ondrej/php
    apt-get update -q
fi

info "Installing nginx, MySQL, Redis, Supervisor, certbot"
apt-get install -y -q nginx mysql-server redis-server supervisor certbot python3-certbot-nginx

IFS=',' read -ra VERS <<< "$PHP_VERSIONS"
for v in "${VERS[@]}"; do
    info "Installing PHP $v and the Laravel extensions"
    apt-get install -y -q "php$v-fpm" "php$v-cli" "php$v-common" "php$v-mysql" "php$v-sqlite3" "php$v-mbstring" \
        "php$v-xml" "php$v-curl" "php$v-zip" "php$v-gd" "php$v-intl" "php$v-bcmath" "php$v-readline" "php$v-opcache" \
        "php$v-redis"
    install -m 644 "$CONFIG_DIR/php/99-trimora.ini" "/etc/php/$v/fpm/conf.d/99-trimora.ini"
    install -m 644 "$CONFIG_DIR/php/99-trimora.ini" "/etc/php/$v/cli/conf.d/99-trimora.ini"
    # CLI runs artisan jobs that may legitimately take long (seeding, zipping backups): no execution-time limit there.
    printf 'max_execution_time = 0\nmemory_limit = 512M\n' > "/etc/php/$v/cli/conf.d/99-trimora-cli.ini"
    # The default "www" pool is not used by any site (each app gets its own pool), but php-fpm refuses to start with
    # zero pools, so it is kept as a near-free on-demand pool instead of being removed.
    if [[ -f "/etc/php/$v/fpm/pool.d/www.conf" ]]; then
        sed -i -E 's/^;?pm = .*/pm = ondemand/; s/^;?pm\.max_children = .*/pm.max_children = 2/; s/^;?pm\.process_idle_timeout = .*/pm.process_idle_timeout = 10s/' "/etc/php/$v/fpm/pool.d/www.conf"
    fi
    "php-fpm$v" -t >/dev/null 2>&1 || die "php-fpm$v -t failed after installing the base configuration"
    systemctl enable --now "php$v-fpm"
    systemctl reload-or-restart "php$v-fpm"
done
# `php` on the command line = the first requested version.
update-alternatives --set php "/usr/bin/php${VERS[0]}" >/dev/null 2>&1 || true

info "Installing Composer (official installer, signature-checked)"
if ! command -v composer >/dev/null; then
    EXPECTED="$(curl -fsSL https://composer.github.io/installer.sig)"
    curl -fsSL https://getcomposer.org/installer -o /tmp/composer-setup.php
    ACTUAL="$(php -r "echo hash_file('sha384', '/tmp/composer-setup.php');")"
    [[ "$EXPECTED" == "$ACTUAL" ]] || die "Composer installer checksum mismatch; aborting"
    php /tmp/composer-setup.php --quiet --install-dir=/usr/local/bin --filename=composer
    rm -f /tmp/composer-setup.php
fi
ok "composer $(composer --version 2>/dev/null | awk '{print $3}')"

info "Installing Node.js LTS (NodeSource) — a build tool only; nothing serves from Node"
if ! command -v node >/dev/null || [[ "$(node -v | cut -c2-3)" -lt 20 ]]; then
    curl -fsSL https://deb.nodesource.com/setup_lts.x | bash -
    apt-get install -y -q nodejs
fi
ok "node $(node -v), npm $(npm -v)"

info "Directories"
install -d -m 755 -o "$TRIMORA_WEB_USER" -g "$TRIMORA_WEB_USER" "$TRIMORA_APPS_DIR"
install -d -m 755 -o "$TRIMORA_WEB_USER" -g "$TRIMORA_WEB_USER" /var/www/.composer /var/www/.npm /var/www/letsencrypt
# The web user clones repositories: give it an .ssh folder (for a deploy key) with GitHub's host keys known,
# so a private-repo clone never stops at an interactive host-key prompt.
install -d -m 700 -o "$TRIMORA_WEB_USER" -g "$TRIMORA_WEB_USER" /var/www/.ssh
if [[ ! -s /var/www/.ssh/known_hosts ]]; then
    ssh-keyscan -t ed25519,rsa github.com 2>/dev/null > /var/www/.ssh/known_hosts || warn "could not fetch GitHub host keys (offline?)"
    chown "$TRIMORA_WEB_USER:$TRIMORA_WEB_USER" /var/www/.ssh/known_hosts; chmod 644 /var/www/.ssh/known_hosts
fi
# Git refuses to operate on a directory owned by another user; the deploy scripts run git as the web user, so this
# only matters for root running git by hand inside an app folder.
git config --system --add safe.directory '*' 2>/dev/null || true
install -d -m 750 -o "$TRIMORA_WEB_USER" -g adm "$TRIMORA_LOG_DIR"
install -d -m 700 "$TRIMORA_SECRETS_DIR"
install -d -m 700 "$TRIMORA_BACKUP_DIR" "$TRIMORA_BACKUP_DIR/db" "$TRIMORA_BACKUP_DIR/files"
# The repo itself is the toolbox on the server; remember where it is for cron jobs.
printf 'TRIMORA_INFRA_DIR=%s\n' "$REPO_ROOT" > /etc/trimora.env
chmod 644 /etc/trimora.env

info "MySQL: loopback only, root via unix socket (no password on the network), app users created per app"
install -m 644 "$CONFIG_DIR/mysql/99-trimora.cnf" /etc/mysql/mysql.conf.d/99-trimora.cnf
systemctl enable --now mysql
systemctl restart mysql
# Equivalent of mysql_secure_installation without prompts.
mysql --protocol=socket -e "DELETE FROM mysql.user WHERE User=''; DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost','127.0.0.1','::1'); DROP DATABASE IF EXISTS test; FLUSH PRIVILEGES;"
ok "mysql $(mysql --version | awk '{print $3}')"

info "Redis: loopback only, bounded memory"
install -m 640 -o redis -g redis "$CONFIG_DIR/redis/99-trimora.conf" /etc/redis/trimora.conf
grep -q '^include /etc/redis/trimora.conf' /etc/redis/redis.conf || echo 'include /etc/redis/trimora.conf' >> /etc/redis/redis.conf
systemctl enable --now redis-server
systemctl restart redis-server

info "nginx: shared snippets, rate-limit zones, Cloudflare real-ip, default site removed"
install -m 644 "$CONFIG_DIR/nginx/snippets/trimora-security-headers.conf" /etc/nginx/snippets/trimora-security-headers.conf
install -m 644 "$CONFIG_DIR/nginx/conf.d/trimora-ratelimit.conf" /etc/nginx/conf.d/trimora-ratelimit.conf
install -m 644 "$CONFIG_DIR/nginx/conf.d/trimora-cloudflare.conf" /etc/nginx/conf.d/trimora-cloudflare.conf
rm -f /etc/nginx/sites-enabled/default
# A catch-all that answers 444 (close) for unknown host names, so scanners hitting the raw IP get nothing.
cat > /etc/nginx/sites-available/000-catch-all <<'EOF'
server { listen 80 default_server; listen [::]:80 default_server; server_name _; return 444; }
EOF
ln -sf /etc/nginx/sites-available/000-catch-all /etc/nginx/sites-enabled/000-catch-all
nginx -t
systemctl enable --now nginx
systemctl reload nginx

info "Supervisor"
systemctl enable --now supervisor

info "Log rotation"
install -m 644 "$CONFIG_DIR/logrotate/trimora" /etc/logrotate.d/trimora
logrotate -d /etc/logrotate.d/trimora >/dev/null 2>&1 || warn "logrotate dry-run reported a problem; check /etc/logrotate.d/trimora"

info "Backups: nightly database and file backups (02:30 and 03:00, VM time = IST after the step above) through cron"
cat > /etc/cron.d/trimora-backups <<EOF
# Installed by trimora-infra bootstrap-server.sh. Logs in $TRIMORA_LOG_DIR/backup.log
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
30 2 * * * root $REPO_ROOT/scripts/backup-database.sh all >> $TRIMORA_LOG_DIR/backup.log 2>&1
0  3 * * * root $REPO_ROOT/scripts/backup-files.sh all >> $TRIMORA_LOG_DIR/backup.log 2>&1
15 * * * * root $REPO_ROOT/scripts/health-check.sh --quiet >> $TRIMORA_LOG_DIR/health.log 2>&1
EOF
chmod 644 /etc/cron.d/trimora-backups

info "Firewall: allow SSH, HTTP, HTTPS; deny everything else inbound"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow OpenSSH >/dev/null
ufw allow 'Nginx Full' >/dev/null
ufw limit OpenSSH >/dev/null              # rate-limits new SSH connections (6 per 30 s)
ufw --force enable >/dev/null
ok "ufw: $(ufw status | sed -n '1p')"

info "fail2ban"
install -m 644 "$CONFIG_DIR/fail2ban/jail.local" /etc/fail2ban/jail.local
systemctl enable --now fail2ban
systemctl restart fail2ban

if [[ "$SKIP_SSH" == "no" ]]; then
    info "SSH hardening for admin user '$ADMIN_USER' (key-only, no root login)"
    id "$ADMIN_USER" >/dev/null 2>&1 || die "admin user '$ADMIN_USER' does not exist; pass --admin-user"
    # Root's key is useless once PermitRootLogin is off, so only the admin user's key counts.
    if [[ ! -s "/home/$ADMIN_USER/.ssh/authorized_keys" ]]; then
        die "no /home/$ADMIN_USER/.ssh/authorized_keys: add your public key before disabling password login"
    fi
    render_template "$CONFIG_DIR/sshd/00-trimora.conf" /etc/ssh/sshd_config.d/00-trimora.conf "ADMIN_USER=$ADMIN_USER"
    chmod 644 /etc/ssh/sshd_config.d/00-trimora.conf
    # sshd keeps the FIRST value it reads for a keyword and includes sshd_config.d/*.conf in name order, which is why
    # the file is 00- (before cloud-init's 50-cloud-init.conf). Validate, reload (never restart), then prove the
    # effective settings with sshd -T; on any failure remove our file so nothing changes.
    if sshd -t 2>/tmp/sshd-t.err; then
        systemctl reload ssh 2>/dev/null || systemctl reload sshd
        if sshd -T 2>/dev/null | grep -qi '^passwordauthentication no' && sshd -T 2>/dev/null | grep -qi '^permitrootlogin no'; then
            ok "sshd reloaded with key-only login; this session stays open. Test a NEW login before closing it."
        else
            rm -f /etc/ssh/sshd_config.d/00-trimora.conf; systemctl reload ssh 2>/dev/null || true
            die "sshd -T does not show the hardened values (another drop-in sets them first); file removed, nothing changed"
        fi
    else
        rm -f /etc/ssh/sshd_config.d/00-trimora.conf
        die "sshd -t rejected the hardened config ($(cat /tmp/sshd-t.err)); nothing was changed"
    fi
else
    warn "SSH hardening skipped (--skip-ssh-hardening)"
fi

info "Unattended security updates"
apt-get install -y -q unattended-upgrades >/dev/null
dpkg-reconfigure -f noninteractive unattended-upgrades >/dev/null 2>&1 || true

echo
ok "Bootstrap complete on $(hostname) — $(nproc) CPU, $(free -h | awk '/Mem:/ {print $2}') RAM, $(df -h / | awk 'NR==2 {print $4}') free on /"
cat <<EOF

Next:
  1. Copy apps/<name>.conf for each application (apps/example.conf is the template).
  2. sudo $REPO_ROOT/scripts/setup-database.sh <name>
  3. sudo $REPO_ROOT/scripts/deploy-laravel.sh <name>      (first run clones, writes .env from the generated DB credentials)
  4. sudo $REPO_ROOT/scripts/setup-nginx-app.sh <name>
  5. Point DNS at this VM, then: sudo $REPO_ROOT/scripts/setup-ssl.sh <name> --email you@example.com
  6. sudo $REPO_ROOT/scripts/health-check.sh
EOF
