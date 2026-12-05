# Deploying an application

All commands run on the VM, inside the clone of this repository (`~/trimora-infra`), with `sudo`.

## 1. Descriptor

```bash
cp apps/example.conf apps/<name>.conf
nano apps/<name>.conf
```

| Key | Meaning |
|---|---|
| `APP_REPO`, `APP_BRANCH` | What to deploy. Private repo: add a read-only deploy key for `www-data` (`sudo -u www-data ssh-keygen -t ed25519 -N "" -f /var/www/.ssh/id_ed25519` — the folder and GitHub's host keys are prepared by the bootstrap — then paste `id_ed25519.pub` under the repo's Settings → Deploy keys) and use the `git@github.com:` URL. |
| `APP_DOMAIN` | The public host. One app = one subdomain. |
| `APP_TYPE` | `laravel` (serves its own Vite build), `laravel-api` (JSON only), `static` (Vite build, no PHP). |
| `APP_VITE` | `yes` runs `npm ci && npm run build` on deploy. |
| `APP_QUEUE_WORKERS` | `0` for `QUEUE_CONNECTION=sync`; otherwise the number of supervisor workers (≤ 8). |
| `APP_SCHEDULER` | `yes` installs the per-minute `schedule:run` cron for this app. |
| `APP_PHP_VERSION` | `8.3` or `8.4`; the bootstrap installs whichever the descriptors name. |
| `APP_UPLOAD_MAX` | nginx `client_max_body_size` and PHP upload/post limits for this app. |

The name is the file name: `[a-z][a-z0-9-]{1,30}`. It becomes the directory, database, DB user, pool, site and
cron names. Commit the descriptor; it holds no secret.

## 2. Database

```bash
sudo ./scripts/setup-database.sh <name>
```

Creates database `<name>` (hyphens → underscores) and user `<name>@localhost` with privileges on that database
only, with a 32-character generated password saved to `/root/.trimora/<name>.db`. Re-running keeps the password;
`--rotate-password` changes it (then re-run the deploy or edit the app's `.env`).

## 3. First deploy (Laravel)

```bash
sudo ./scripts/deploy-laravel.sh <name>
```

Clones into `/var/www/apps/<name>` as `www-data`, runs Composer (no dev) and the Vite build, writes `.env` from the
repository's `.env.example` with production values and the generated DB credentials, generates `APP_KEY`, runs
migrations, caches config/routes/views, fixes permissions (code 644/755, `storage` and `bootstrap/cache` writable,
nothing executable), installs the scheduler cron, and sets up workers if declared.

**Review `.env` afterwards** for keys the script cannot know (mail, SMS, third-party APIs):
`sudo nano /var/www/apps/<name>/.env` then `cd /var/www/apps/<name> && sudo -u www-data php8.x artisan config:cache`.

## 4. Web server and certificate

```bash
sudo ./scripts/setup-nginx-app.sh <name>
# Cloudflare DNS: A <name>.<domain> → VM public IP, "DNS only" (grey cloud) for now
sudo ./scripts/setup-ssl.sh <name> --email ops@example.com
# now switch the record to Proxied and Cloudflare SSL/TLS → Full (strict)
sudo ./scripts/health-check.sh
```

Open `https://<name>.<domain>`.

## 5. Every release

```bash
cd ~/trimora-infra && git pull            # if the infra scripts changed
sudo ./scripts/deploy-laravel.sh <name>   # or --ref v1.4.2 to pin a tag; --no-build when only PHP changed
```

The site shows Laravel's maintenance page only during the migration step (seconds); if a migration fails the
script brings the site back up and exits non-zero. Roll back code with `--ref <previous tag>`; roll back data
with docs/RESTORE.md.

## AUSHVAN specifics (`apps/aushvan.conf`)

- Laravel 13, React/Vite bundled, PHP 8.4, MySQL; `QUEUE_CONNECTION=sync`, so no workers. The scheduler runs the
  nightly verified backup (`backup:run --if-due` at 21:30 shop time) — keep `APP_SCHEDULER=yes`.
- `.env.example` in the repo already has `SANCTUM_STATEFUL_DOMAINS`; the deploy fills it with the domain. Sign-in
  works only over HTTPS on exactly that host (secure cookie), so do step 4 before testing sign-in.
- The app's own backups land in `storage/app/backups` (excluded from `backup-files.sh` because they are already
  backups; `backup-database.sh` covers the database). Set `BACKUP_LOCAL_DIR` in `.env` if the shop wants them elsewhere.
- Uploads (product photos, backup zips for restore) can be a few tens of MB: `APP_UPLOAD_MAX=64M`.
- `php artisan app:ready` exists in the app for hosts without a shell; on this VM `deploy-laravel.sh` does the same
  work, so it is not needed.
- Demo data: `cd /var/www/apps/aushvan && sudo -u www-data php8.4 artisan db:seed --class=DemoDataSeeder --force` on a **fresh** database
  only (never on a real shop's data).

## Static React (separate frontend)

**Preferred: Cloudflare Pages** (free). Connect the frontend repository in the Cloudflare dashboard → Workers &
Pages → Create → Pages → build command `npm run build`, output `dist`, environment variable `VITE_API_URL=https://api.<domain>`.
Pages gives a global CDN, HTTPS and preview deployments per branch, and uses no VM memory. On the Laravel API
(`APP_TYPE=laravel-api`) set `config/cors.php` allowed origins to the Pages domain and, with Sanctum cookies,
`SANCTUM_STATEFUL_DOMAINS` and `SESSION_DOMAIN` accordingly.

**On the VM** (only when it must share the host): `APP_TYPE=static`, then

```bash
sudo ./scripts/deploy-react.sh <name> --api-url https://api.<domain>
sudo ./scripts/setup-nginx-app.sh <name>
sudo ./scripts/setup-ssl.sh <name> --email ops@example.com
```

The build is copied to `public.new` and renamed over `public` in one step, so visitors never see a half-deployed
site. `index.html` is served with `no-cache`; hashed assets are cached for 30 days.

## Removing an application

```bash
sudo rm /etc/nginx/sites-enabled/<name>.conf /etc/php/8.x/fpm/pool.d/<name>.conf /etc/cron.d/trimora-<name>
sudo rm -f /etc/supervisor/conf.d/<name>-worker.conf && sudo supervisorctl reread && sudo supervisorctl update
sudo nginx -t && sudo systemctl reload nginx php8.x-fpm
sudo ./scripts/backup-database.sh <name> && sudo ./scripts/backup-files.sh <name>     # last copies
sudo mysql -e "DROP DATABASE \`<name>\`; DROP USER '<name>'@'localhost';"
sudo rm -rf /var/www/apps/<name> /root/.trimora/<name>.db
sudo certbot delete --cert-name <name>.<domain>
```
