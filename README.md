# trimora-infra

Reusable, ₹0-first hosting for TriMora Technologies applications (AUSHVAN, KDH, whatever comes next):
several Laravel + React + MySQL apps on **one Ubuntu 24.04 VM**, set up and operated by the scripts in this
repository. The same scripts run on an Oracle Cloud Always-Free A1 VM and on an AWS Ubuntu instance.

## Architecture

```
                 Cloudflare (free)            one Ubuntu 24.04 VM (Oracle A1 2 OCPU / 12 GB, or AWS)
   browser ───▶  DNS · proxy/CDN · WAF  ───▶  nginx :80/:443  (one server block per app, Let's Encrypt)
                                                 ├── /var/www/apps/aushvan   PHP-FPM pool "aushvan"  ─┐
                                                 ├── /var/www/apps/kdh       PHP-FPM pool "kdh"      ─┼─▶ MySQL 127.0.0.1 (one DB + user per app)
                                                 └── /var/www/apps/<next>    PHP-FPM pool "<next>"   ─┘   Redis 127.0.0.1 (cache/sessions)
                                              cron: per-app `artisan schedule:run`, nightly backups, hourly health check
                                              supervisor: queue workers only for apps that declare them
   static React frontends ───▶ Cloudflare Pages (free) — or nginx on the VM when they must share the host
```

Isolation per application: own directory, own `.env` (never in Git), own MySQL database and least-privilege
user (localhost only), own nginx site and PHP-FPM pool (own socket, log, `open_basedir`, memory limits), own
scheduler cron, own optional queue workers, independent deploy command.

Everything about an app that is *not* a secret lives in one descriptor, `apps/<name>.conf`
(repository, branch, domain, type, PHP version, worker count). Secrets are generated on the server.

## Repository layout

```
scripts/
  bootstrap-server.sh   fresh Ubuntu → full host (nginx, PHP, MySQL, Redis, Node, supervisor, certbot, UFW, fail2ban, cron, SSH hardening)
  setup-database.sh     one DB + least-privilege user per app, generated password kept in /root/.trimora/<app>.db
  deploy-laravel.sh     clone/update, composer, npm build, first .env, key, migrate, caches, permissions, cron, workers
  deploy-react.sh       build a separate Vite frontend and publish it atomically (or use Cloudflare Pages)
  setup-nginx-app.sh    nginx site + PHP-FPM pool from the templates; validated before reload
  setup-supervisor.sh   queue workers (only when APP_QUEUE_WORKERS > 0)
  setup-ssl.sh          Let's Encrypt via certbot --nginx, DNS sanity check, renewal dry run
  backup-database.sh    verified mysqldump per app, retention
  backup-files.sh       storage/app + .env per app, retention
  restore-database.sh   restore a dump (safety dump first, maintenance mode)
  health-check.sh       services, disk, memory, exposure, per-app HTTP/cert/cron/backup/worker status
  validate.sh           local checks (syntax, shellcheck, templates, consistency) — what CI runs
  lib/common.sh         shared helpers, defaults, descriptor loader, template renderer
config/
  nginx/                site templates, security headers snippet, rate-limit zones, Cloudflare real-ip
  php/                  per-app FPM pool template, server-wide php.ini
  supervisor/           worker template
  mysql/ redis/ sshd/ fail2ban/ logrotate/
apps/
  example.conf          descriptor template      aushvan.conf   AUSHVAN's descriptor
docs/
  ORACLE.md AWS.md NEW_APP_DEPLOYMENT.md BACKUPS.md RESTORE.md SECURITY.md TROUBLESHOOTING.md
```

## Prerequisites

- An Ubuntu 24.04 VM you can SSH into with a key as a sudo user (`ubuntu` on both Oracle and AWS images).
  Creating it: [docs/ORACLE.md](docs/ORACLE.md) (preferred, Always Free) or [docs/AWS.md](docs/AWS.md) (fallback).
- Ports 22, 80, 443 open in the cloud firewall (Oracle security list / AWS security group). Nothing else.
- A domain in Cloudflare for the apps (one subdomain per app). Until then, apps work on the VM by IP only
  for testing; HTTPS needs a name.
- Git access to each application repository from the VM (public repo, or a read-only deploy key).

## Initial setup (once per VM)

```bash
ssh ubuntu@<vm-ip>
sudo apt-get install -y git
git clone https://github.com/maheshekmore079994-pixel/trimora-infra.git ~/trimora-infra
cd ~/trimora-infra
sudo ./scripts/bootstrap-server.sh            # ~5–8 min. Keep this SSH session open and test a NEW login after.
```

`bootstrap-server.sh` is idempotent: after editing anything under `config/`, pull and run it again.
It installs every PHP version named by `apps/*.conf` (8.3 by default, 8.4 for AUSHVAN).

## Deploying a Laravel application

```bash
cp apps/example.conf apps/<name>.conf && nano apps/<name>.conf     # repo, branch, domain, type, PHP version
sudo ./scripts/setup-database.sh <name>                            # DB + user + generated password
sudo ./scripts/deploy-laravel.sh <name>                            # first run: clone, build, write .env, key, migrate
sudo ./scripts/setup-nginx-app.sh <name>                           # nginx site + PHP-FPM pool
# create the DNS record (Cloudflare: A <name>.<domain> → VM IP, DNS-only while the certificate is issued)
sudo ./scripts/setup-ssl.sh <name> --email ops@example.com         # Let's Encrypt + redirect + HSTS
sudo ./scripts/health-check.sh
```

Every later release is one command: `sudo ./scripts/deploy-laravel.sh <name>` (fetch, build, migrate inside
a short maintenance window, caches, worker restart). Pin a tag or commit with `--ref v1.2.0`.
Full walkthrough and the AUSHVAN specifics: [docs/NEW_APP_DEPLOYMENT.md](docs/NEW_APP_DEPLOYMENT.md).

## Deploying a React application

Two patterns are supported:

1. **React inside Laravel (Vite)** — the AUSHVAN pattern. Nothing extra: `APP_VITE=yes` makes
   `deploy-laravel.sh` run `npm ci && npm run build`; Laravel serves the build.
2. **Separate React frontend + Laravel API** — deploy the API as `APP_TYPE=laravel-api`; host the frontend on
   **Cloudflare Pages** (free, global CDN, build from the Git repo, zero VM memory) with `VITE_API_URL` pointing at
   the API's domain and CORS/Sanctum configured for the Pages domain. Only when the frontend must sit on the
   VM (same origin required, private network), use `APP_TYPE=static` + `deploy-react.sh`.

## Databases

Self-hosted MySQL 8 on the VM, bound to 127.0.0.1 (also blocked by UFW), root only through the unix socket.
`setup-database.sh <app>` makes `<app>` database + `<app>@localhost` user with privileges on that database only;
the password is generated, stored in `/root/.trimora/<app>.db` (600) and written into the app's `.env` by the first
deploy. No managed database (RDS etc.) is ever created.

## Backups and restore

Nightly cron: `backup-database.sh all` (02:30, verified mysqldump, 14 days) and `backup-files.sh all`
(03:00, storage + .env, 7 days) under `/var/backups/trimora/`. Off-site copies at ₹0 and the restore drill:
[docs/BACKUPS.md](docs/BACKUPS.md), [docs/RESTORE.md](docs/RESTORE.md).

## Free-tier constraints and the cost rule

- **Oracle Always Free**: up to 4 OCPU / 24 GB A1 in total, 200 GB block storage, 10 TB egress/month, no
  expiry. The target here is 2 OCPU / 12 GB in Mumbai; AD-1 is often "Out of capacity" — [docs/ORACLE.md](docs/ORACLE.md)
  has the retry procedure. Nothing in this repo creates a paid Oracle resource.
- **AWS Free Plan**: credits and 6-month limits; the instance types, storage and egress that stay free are listed
  in [docs/AWS.md](docs/AWS.md) with what starts billing when the credits end. Treat AWS as temporary.
- **Cloudflare free**: DNS, proxy, SSL, Pages, basic WAF/rate limiting. Used for DNS and the static frontends.
- The scripts never enable a cloud service that bills on its own (no RDS, ElastiCache, load balancer, NAT
  gateway, paid monitoring or backup service). Monitoring is the hourly `health-check.sh` log; alerts can be
  wired to a free channel (docs/TROUBLESHOOTING.md).

## Validation

`./scripts/validate.sh` runs locally and in CI (`.github/workflows/validate.yml`): bash syntax, shellcheck,
LF line endings, executable bits, descriptor format, every template renders with no placeholder left, nginx ↔
PHP-FPM socket agreement, rate-limit zones defined, referenced files exist, every script documented.
CI additionally runs the real `nginx -t`, `sshd -t`, `php-fpm -t` and `supervisorctl reread` against the rendered
files on an Ubuntu 24.04 runner. MySQL grants, certbot, UFW and the deploy flow itself can only be exercised on a
VM; the scripts run their own checks before applying anything there.

## Status

Phase 1 (provider-neutral scripts and configs) and Phase 2 (local validation) are done. Phase 3 (Oracle) and
Phase 4 (AWS) are written as runbooks and wait for a VM; no cloud resource has been created by this repository.
