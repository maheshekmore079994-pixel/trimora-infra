# Restore

Three situations, from least to most serious.

## A. A bad release (code)

```bash
sudo ./scripts/deploy-laravel.sh <app> --ref <previous tag or commit>
```

Migrations are not rolled back automatically; if the release added one that the old code cannot live with, follow B.

## B. Bad data (restore the database)

```bash
ls -la /var/backups/trimora/db/<app>/                                  # pick the dump
sudo ./scripts/restore-database.sh <app> /var/backups/trimora/db/<app>/<app>-YYYYMMDD-HHMMSS.sql.gz --yes
```

The script makes a fresh safety dump of the *current* database first (so a restore is itself reversible), puts
the app in maintenance mode, drops every table in the app's database, loads the dump, clears Laravel's caches and
brings the app back. Only the app's own MySQL user is used; it cannot touch another app's database.

For the application files (uploads): `sudo tar -C /var/www/apps/<app> -xzf /var/backups/trimora/files/<app>/<file>.tar.gz storage/app`
then `sudo chown -R www-data:www-data /var/www/apps/<app>/storage`.

## C. The VM is gone (rebuild)

Needs: this repository, the application repositories, and the off-site copies of `/var/backups/trimora/`
(docs/BACKUPS.md). Order:

1. Create a VM (docs/ORACLE.md or docs/AWS.md), clone trimora-infra, `sudo ./scripts/bootstrap-server.sh`.
2. For each app: `sudo ./scripts/setup-database.sh <app>` (new password; fine) and
   `sudo ./scripts/deploy-laravel.sh <app> --no-migrate` (clones, writes a fresh `.env` with the new credentials).
3. Fetch the off-site copies: `rclone copy r2:trimora-backups/db/<app> /var/backups/trimora/db/<app>` (and `files/`).
4. `sudo ./scripts/restore-database.sh <app> <newest dump> --yes`.
5. Restore the files archive (section B). Compare the old `.env` from that archive with the new one and carry over
   app-specific keys and the **old `APP_KEY`** (encrypted columns and remember-tokens depend on it):
   `sudo nano /var/www/apps/<app>/.env`, then `sudo -u www-data php8.x artisan config:cache`.
6. `sudo ./scripts/deploy-laravel.sh <app>` once more (runs any migrations newer than the dump, re-caches).
7. `sudo ./scripts/setup-nginx-app.sh <app>`; point DNS at the new IP; `sudo ./scripts/setup-ssl.sh <app> --email …`.
8. `sudo ./scripts/health-check.sh`.

## AUSHVAN's own backups

The app also makes verified zip backups (database copy + uploads + manifest) that the shop downloads to its PC
and can restore from the desktop build or with `php artisan backup:restore <zip>` on the server. Those cover the
case where the shop needs its data back without TriMora's help; the VM-level backups above cover the case where
the host is lost. Keep both.

## Drill

Once after the first deploy and then every few months, on a throwaway database:

```bash
sudo ./scripts/setup-database.sh drill
sudo ./scripts/backup-database.sh <app>
sudo mysql -e "GRANT ALL ON \`drill\`.* TO '<app>'@'localhost'"      # temporary, to load the dump into 'drill'
zcat /var/backups/trimora/db/<app>/<newest>.sql.gz | sudo mysql drill
sudo mysql -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='drill'"
sudo mysql -e "REVOKE ALL ON \`drill\`.* FROM '<app>'@'localhost'; DROP DATABASE drill; DROP USER 'drill'@'localhost'"
sudo rm /root/.trimora/drill.db
```

Record the date in docs/BACKUPS.md's checklist.
