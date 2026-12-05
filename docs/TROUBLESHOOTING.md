# Troubleshooting

Start with `sudo ./scripts/health-check.sh`. It names the failing piece; the sections below say what to look at.

## Where things are

| What | Where |
|---|---|
| App code | `/var/www/apps/<app>` (`.env` inside, 640) |
| App logs | `/var/www/apps/<app>/storage/logs/laravel-*.log` |
| nginx per-app logs | `/var/log/nginx/<app>.access.log`, `<app>.error.log` |
| PHP errors per app | `/var/log/trimora/<app>-php.log` |
| Scheduler output | `/var/log/trimora/<app>-schedule.log` |
| Queue workers | `/var/log/trimora/<app>-worker.log`, `sudo supervisorctl status` |
| Backups | `/var/backups/trimora/{db,files}/<app>/`, log `/var/log/trimora/backup.log` |
| Health log (hourly) | `/var/log/trimora/health.log` |
| DB credentials | `/root/.trimora/<app>.db` |
| nginx site / FPM pool | `/etc/nginx/sites-available/<app>.conf`, `/etc/php/8.x/fpm/pool.d/<app>.conf` |
| Cron | `/etc/cron.d/trimora-<app>`, `/etc/cron.d/trimora-backups` |

## Symptoms

**502 Bad Gateway** — PHP-FPM pool down or socket mismatch. `sudo systemctl status php8.x-fpm`;
`ls -la /run/php/` must show `php8.x-fpm-<app>.sock`; `sudo php-fpm8.x -t`. Re-run `setup-nginx-app.sh <app>`.

**500 / blank page** — `tail -n 50 /var/www/apps/<app>/storage/logs/laravel-$(date +%F).log`. Usual causes: a
missing `.env` key (then `config:cache` again), a permission on `storage/` (`deploy-laravel.sh` fixes them), a
migration that did not run (`cd /var/www/apps/<app> && sudo -u www-data php8.x artisan migrate:status`).

**"419 Page Expired" / sign-in loops / CSRF** — `APP_URL` must be `https://<domain>`, `SESSION_SECURE_COOKIE=true`
needs HTTPS end to end (Cloudflare **Full**, not Flexible), `SANCTUM_STATEFUL_DOMAINS` must equal the host exactly.
After editing `.env`: `cd /var/www/apps/<app> && sudo -u www-data php8.x artisan config:cache`.

**429 Too Many Requests** — nginx rate limit (`trimora_login` 5 r/min on sign-in paths, `trimora_general` 30 r/s).
Legitimate bursts: raise the numbers in `config/nginx/conf.d/trimora-ratelimit.conf`, re-run bootstrap, reload.

**Certificate not issued** — `setup-ssl.sh` checks DNS first; the A record must resolve to the VM's public IP and
Cloudflare must be DNS-only during issuance. Port 80 must reach nginx (Oracle: both the security list and the
in-VM iptables, docs/ORACLE.md). `sudo certbot certificates`, `journalctl -u certbot.timer`.

**Site reachable by IP but not by name / Oracle VM unreachable on 80/443** — Oracle's image-level iptables
(docs/ORACLE.md "Open ports"). `sudo iptables -L INPUT -n --line-numbers`.

**Locked out of SSH** — `bootstrap-server.sh` keeps the running session alive and only reloads sshd after
`sshd -t`. If a new login fails: in the still-open session `sudo rm /etc/ssh/sshd_config.d/00-trimora.conf && sudo
systemctl reload ssh`, fix the key, re-run. Without an open session use the provider's console (Oracle Cloud Shell
console connection / AWS EC2 Instance Connect or serial console).

**Scheduler not running** — `cat /etc/cron.d/trimora-<app>`, `sudo systemctl status cron`,
`cd /var/www/apps/<app> && sudo -u www-data php8.x artisan schedule:list`. The log only grows when a task runs.

**Queue stuck** — `sudo supervisorctl status`, `sudo supervisorctl restart <app>-worker:*`,
`cd /var/www/apps/<app> && sudo -u www-data php8.x artisan queue:failed`.

**Disk filling** — `sudo du -xh --max-depth=2 /var /var/www | sort -h | tail -n 20`. Usual suspects: Laravel
logs (`LOG_CHANNEL=daily` + logrotate keeps 8 weeks), `node_modules` (deleted after each build if space is tight:
`rm -rf /var/www/apps/<app>/node_modules`), old backups (`--keep-days`), MySQL binary logs
(`SET PERSIST binlog_expire_logs_seconds = 259200`).

**Memory pressure** — `free -h`, `ps aux --sort=-rss | head`. Lower `pm.max_children` in the busy app's pool, lower
`innodb_buffer_pool_size`, add swap (docs/AWS.md). A build (`npm run build`) can need 1–2 GB briefly; on a 1 GB
instance build with `NODE_OPTIONS=--max-old-space-size=768` or build on the PC and commit the output.

**MySQL refuses the app user** — `/root/.trimora/<app>.db` and the app's `.env` disagree (password rotated without
redeploy). Copy the values over, `config:cache`.

**fail2ban banned me** — `sudo fail2ban-client status sshd`, `sudo fail2ban-client set sshd unbanip <ip>`.

## Alerts at ₹0

The hourly `health-check.sh --quiet` appends problems to `/var/log/trimora/health.log`. To be told about them,
pipe the non-zero case to a free channel — a Telegram bot message or an e-mail through a free SMTP relay — by
editing the cron line in `/etc/cron.d/trimora-backups`, for example:

```
15 * * * * root /home/ubuntu/trimora-infra/scripts/health-check.sh --quiet >> /var/log/trimora/health.log 2>&1 || { . /etc/trimora-alerts.env; curl -s -X POST "https://api.telegram.org/bot$TOKEN/sendMessage" -d chat_id="$CHAT" -d text="$(hostname): health check failed"; }
```

(`/etc/trimora-alerts.env` holds `TOKEN=…` and `CHAT=…`, mode 600, not in Git; the path to the repository is
wherever it was cloned, `/home/ubuntu/trimora-infra` in the README.)

## Getting a clean slate for one app

See docs/NEW_APP_DEPLOYMENT.md "Removing an application", then redo steps 2–4.
