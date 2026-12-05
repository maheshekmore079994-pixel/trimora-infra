#!/usr/bin/env bash
# Obtains a free Let's Encrypt certificate for one application's domain with certbot's nginx plugin, which
# adds the HTTPS server block and the HTTP->HTTPS redirect to the site installed by setup-nginx-app.sh.
# Renewal is automatic (certbot's systemd timer); this script also proves renewal works with a dry run.
#
#   sudo ./scripts/setup-ssl.sh <app> --email you@example.com [--staging]
#
# Cloudflare in front of the site: issuance needs the HTTP-01 challenge to reach this VM. Either keep the DNS
# record "DNS only" (grey cloud) until the certificate exists, then proxy it and set SSL mode to "Full (strict)";
# or skip certbot and install a Cloudflare Origin Certificate by hand (docs/SECURITY.md). Never use "Flexible".

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

APP="${1:-}"; shift || true
EMAIL=""; STAGING=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --email) EMAIL="$2"; shift 2 ;;
        --staging) STAGING="--staging"; shift ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done
require_root "$APP"
load_app_conf "$APP"
require_cmd certbot nginx dig
[[ "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[a-z]{2,}$ ]] || die "--email is required (Let's Encrypt expiry notices go there)"
[[ -f "/etc/nginx/sites-enabled/$APP_NAME.conf" ]] || die "run setup-nginx-app.sh $APP_NAME first"

info "Checking that $APP_DOMAIN resolves to this VM"
MY_IP="$(curl -fsS --max-time 5 https://api.ipify.org || curl -fsS --max-time 5 https://ifconfig.me || true)"
DNS_IPS="$(dig +short A "$APP_DOMAIN" | tr '\n' ' ')"
if [[ -z "$DNS_IPS" ]]; then
    die "$APP_DOMAIN has no A record yet. Create it (A -> ${MY_IP:-the public IP of this VM}) and wait for it to propagate."
elif [[ -n "$MY_IP" && "$DNS_IPS" != *"$MY_IP"* ]]; then
    warn "$APP_DOMAIN resolves to [$DNS_IPS] but the public IP of this VM is $MY_IP."
    warn "If Cloudflare proxies the record (orange cloud), switch it to DNS-only for the issuance, or use an Origin Certificate."
    [[ "${FORCE:-no}" == "yes" ]] || die "aborting (FORCE=yes to try anyway)"
fi

info "Requesting the certificate (certbot --nginx) ${STAGING:+[STAGING: not trusted by browsers]}"
# shellcheck disable=SC2086
certbot --nginx --non-interactive --agree-tos --email "$EMAIL" --redirect --hsts --no-eff-email \
    -d "$APP_DOMAIN" $STAGING

nginx -t && systemctl reload nginx
ok "https://$APP_DOMAIN is live; HTTP redirects to HTTPS"

info "Dry-run renewal (proves the timer will succeed)"
certbot renew --dry-run --cert-name "$APP_DOMAIN" >/tmp/certbot-dryrun.log 2>&1 \
    && ok "renewal dry run passed; certbot.timer: $(systemctl is-active certbot.timer)" \
    || warn "renewal dry run failed; see /tmp/certbot-dryrun.log"

echo "Laravel: make sure the app's .env has APP_URL=https://$APP_DOMAIN and (for Sanctum) SANCTUM_STATEFUL_DOMAINS=$APP_DOMAIN."
