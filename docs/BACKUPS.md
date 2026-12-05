# Backups

Two nightly jobs from `/etc/cron.d/trimora-backups` (installed by `bootstrap-server.sh`), logging to
`/var/log/trimora/backup.log`:

| Time (server clock, IST) | Script | What | Where | Keeps |
|---|---|---|---|---|
| 02:30 | `backup-database.sh all` | `mysqldump --single-transaction` of every app database, gzip | `/var/backups/trimora/db/<app>/<app>-<timestamp>.sql.gz` | 14 days |
| 03:00 | `backup-files.sh all` | `storage/app` (minus framework cache and the app's own backup zips), `.env`, `public/uploads` | `/var/backups/trimora/files/<app>/<app>-files-<timestamp>.tar.gz` | 7 days |

Both can be run by hand any time, for one app or all; run `backup-database.sh <app>` before any risky change.

## What "verified" means here

A database dump counts only after `gzip -t` passes **and** the file ends with mysqldump's `-- Dump completed`
marker; a partial dump (disk full, killed process) is deleted, not kept. A file archive counts only after
`gzip -t` and a full `tar -t` listing succeed. Failures exit non-zero and appear in `backup.log`; `health-check.sh`
flags an app whose newest database backup is older than 30 hours.

Change retention with `--keep-days N` or the env defaults in `scripts/lib/common.sh`
(`TRIMORA_DB_BACKUP_KEEP_DAYS`, `TRIMORA_FILE_BACKUP_KEEP_DAYS`).

## Off-site copies (the VM is a single point of failure)

The backups above are on the same disk as the data. A copy elsewhere costs nothing with any of these:

1. **Cloudflare R2** — 10 GB storage and 10 GB/month class-B operations free, **no egress charge**. S3-compatible,
   works with `rclone`. Preferred.
2. **Oracle Object Storage** — 20 GB Always Free in the same tenancy (Standard tier). S3-compatible via
   Customer Secret Keys; `rclone` works. Same cloud as the VM, so a tenancy-level problem affects both.
3. **The shop PC** — AUSHVAN already downloads its own verified backup to the PC from Settings → Backup; that is
   an independent copy of the most important data.

Set up `rclone` once (`apt install rclone`, `rclone config` with the bucket's access keys stored in
`/root/.config/rclone/rclone.conf`, mode 600, never in Git), then add to `/etc/cron.d/trimora-backups`:

```
45 3 * * * root rclone sync /var/backups/trimora r2:trimora-backups --transfers 2 --log-level NOTICE >> /var/log/trimora/backup.log 2>&1
```

Cost statement for the bucket: R2 free allowance 10 GB; above it $0.015/GB/month. At the retention above, a few
small apps stay well under 1 GB. Enable the bucket without a payment method attached where the provider allows
it, so overage cannot bill silently.

## Do not rely on provider snapshots

Oracle allows 5 free block-volume backups and AWS 1 GB of snapshots; both are convenient for a whole-VM rollback
but are not application backups (no consistency guarantee for MySQL, not restorable to another provider). Use
them in addition, never instead.

## Checklist

- [ ] `sudo ./scripts/backup-database.sh all` runs clean after the first deploy.
- [ ] `ls -la /var/backups/trimora/db/<app>/` shows a file after the first 02:30.
- [ ] Off-site sync configured and `rclone ls r2:trimora-backups` lists the files.
- [ ] A restore drill (docs/RESTORE.md) done once, on a throwaway database, and dated here: ____
