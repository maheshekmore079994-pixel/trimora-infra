# Security baseline

What `bootstrap-server.sh` and the per-app scripts put in place, and what stays a human responsibility.

## Network

| Layer | Rule |
|---|---|
| Cloud firewall (Oracle security list / AWS security group) | Inbound 22, 80, 443 only. |
| UFW on the VM | `default deny incoming`, allow `OpenSSH` (rate-limited: 6 new connections / 30 s per IP), `Nginx Full`. |
| MySQL | `bind-address = 127.0.0.1`, X plugin off, root only via unix socket, app users `@localhost` only. |
| Redis | `bind 127.0.0.1 ::1`, protected mode, dangerous commands renamed away, 256 MB cap. |
| nginx | Unknown host names get connection close (`return 444`); dotfiles, `.env`, logs, SQL and scripts never served; `server_tokens off`; security headers on every response; request rate limits (30 r/s general, 5 r/min on sign-in paths, HTTP 429). |
| Cloudflare (when proxied) | Real client IPs restored from `CF-Connecting-IP` for logs, limits and fail2ban. Use **Full (strict)** SSL. Optionally restrict 80/443 to Cloudflare's IP ranges once everything is proxied. |

`health-check.sh` fails if 3306 or 6379 ever listen on a non-loopback address or UFW is inactive.

## SSH

`config/sshd/00-trimora.conf`: key-only (`PasswordAuthentication no`, `KbdInteractiveAuthentication no`), no root
login, `AllowUsers <admin>`, `MaxAuthTries 4`, no X11. The bootstrap refuses to apply it if the admin user has no
`authorized_keys`, validates with `sshd -t`, **reloads** (never restarts) sshd, and removes its file again if the
validation fails. Always open a second terminal and confirm a new login works before closing the first.

fail2ban (`config/fail2ban/jail.local`): sshd aggressive mode, nginx bot/limit-req jails, bans through UFW for an
hour, private ranges never banned.

## Application isolation

- Each app has its own PHP-FPM pool: own unix socket, own error log, `open_basedir` limited to the app folder plus
  `/tmp`, own memory and upload limits. One misbehaving app cannot read another's files or exhaust the other
  pools' workers.
- Code is owned by `www-data` but mode 644/755; only `storage/` and `bootstrap/cache/` are writable, and nothing
  under `storage/` is executable. `.env` is 640.
- Each app has its own MySQL user with privileges on its own database only (no `GRANT`, `SUPER`, `FILE`, `PROCESS`).
- Queue workers run as `www-data` with `--max-time` and `--memory` bounds.

## Secrets

- Never in Git: `.env`, `/root/.trimora/*.db` (generated DB passwords, 600), rclone config, deploy keys.
  `.gitignore` in this repository blocks `*.env`, `*.db`, `*.pem`, `*.key`.
- `setup-database.sh` prints nothing secret to the terminal except on explicit request; the credential file is the
  record. Rotate with `--rotate-password` and redeploy.
- The owner's rule for conversations with tooling: passwords go in a local file, never in chat.

## Updates

`unattended-upgrades` installs security updates daily. Kernel updates need a reboot; `health-check.sh` does not
reboot anything. Plan a reboot when `/var/run/reboot-required` exists (`ls /var/run/reboot-required*`).

## HTTPS

Let's Encrypt via certbot's nginx plugin with HTTP→HTTPS redirect and HSTS; renewal by `certbot.timer`, proven with
a dry run at setup. Certificate days-left is in `health-check.sh`. With Cloudflare proxied, an alternative is a
Cloudflare Origin Certificate (15 years, trusted only by Cloudflare): paste the cert and key into
`/etc/ssl/trimora/<domain>.{pem,key}` (600), reference them in the server block, and skip certbot.

## Not covered (deliberately, at ₹0)

- No WAF beyond Cloudflare's free managed rules; no intrusion detection; no central log shipping.
- No MFA on SSH (keys only). Protect the private key; use a passphrase.
- No per-app Linux users (all pools run as `www-data`, separated by `open_basedir` and file modes). If an app from
  a third party is ever hosted, give it its own user and pool `user =` line.
- Audit of each application's own security (authorisation, uploads, rate limits inside Laravel) is the application
  repository's job; AUSHVAN documents its own in `docs/SECURITY_AND_BACKUP.md`.
