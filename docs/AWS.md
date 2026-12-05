# AWS — temporary fallback (ap-south-1, Mumbai)

AWS is a **fallback and testing platform**, not the long-term free home. The account is on the AWS Free Plan with
credits; most of what is "free" there is either credit-funded or limited to 6 months, and some things bill from
day one. Nothing here is created automatically: every step is a console action the owner performs after reading
the cost statement.

## Cost statement

| Resource | Free status on the AWS Free Plan | Possible charges | Free after credits end? |
|---|---|---|---|
| EC2 **t4g.small** (2 vCPU arm64, 2 GB) | 750 h/month free until 31 Dec 2025 promotion ended for new accounts; after that it is credit-funded | ~₹1,100/month on-demand once credits are gone | **No** |
| EC2 **t3.micro / t2.micro** (1 GB) | 750 h/month inside the Free Plan window (12 months on legacy free tier; credit-funded on the new plan) | ~₹700/month after | **No** |
| EBS gp3 storage, 30 GB | Free within the plan window | ~₹7/GB/month after | **No** |
| Public IPv4 address | **Billed hourly since Feb 2024 (~$3.6/month)** unless the account is within the first 12 months of the 750 h free allowance | Yes, immediately on an older account | **No** |
| Data out, 100 GB/month | Free (all accounts) | Charged above | Yes |
| Snapshots | 1 GB free | Per GB after | No |
| **Never create**: RDS, ElastiCache, ALB/NLB, NAT gateway, Elastic IP left unattached, CloudWatch detailed monitoring, AWS Backup plans | | Recurring | |

Conclusion: an AWS instance is acceptable for a demo or while Oracle has no capacity, with a **calendar reminder to
terminate it** before the plan window or the credits end. Check *Billing → Free Tier* weekly.

## Create the instance (console)

1. EC2 → Launch instance, region **ap-south-1**. Name `trimora-app-1`.
2. AMI: **Ubuntu Server 24.04 LTS** (arm64 for t4g, x86_64 for t3). Both work with the scripts.
3. Instance type: **t4g.small** (2 GB) if it shows the free-tier label; otherwise **t3.micro** (1 GB). With 1 GB, add
   swap (below) and keep to one or two apps; the scripts' MySQL defaults assume ≥ 2 GB, so set
   `innodb_buffer_pool_size = 128M` in `config/mysql/99-trimora.cnf` before bootstrap on a 1 GB instance.
4. Key pair: your existing key (ed25519). No password login.
5. Network: default VPC, public subnet, auto-assign public IP. **Security group** inbound: `22` (your IP only if it is
   stable, else 0.0.0.0/0 with UFW+fail2ban behind it), `80`, `443`. No 3306, no 6379.
6. Storage: 20–30 GB gp3. Launch.

A stopped instance keeps billing its EBS volume and its public IPv4; **terminate** when done, not stop.

## Swap on a small instance

```bash
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
echo 'vm.swappiness=10' | sudo tee /etc/sysctl.d/99-swap.conf && sudo sysctl -p /etc/sysctl.d/99-swap.conf
```

## Bootstrap

Identical to Oracle:

```bash
ssh ubuntu@<public-ip>
sudo apt-get update && sudo apt-get install -y git
git clone https://github.com/maheshekmore079994-pixel/trimora-infra.git ~/trimora-infra
cd ~/trimora-infra && sudo ./scripts/bootstrap-server.sh
```

The security group replaces Oracle's security list; there are no extra in-VM iptables rules on AWS images.

## Moving from AWS to Oracle later

1. On AWS: `sudo ./scripts/backup-database.sh all && sudo ./scripts/backup-files.sh all`; copy
   `/var/backups/trimora/` and `/root/.trimora/` to the PC with `scp`.
2. On Oracle: bootstrap, `setup-database.sh <app>` for each app, copy `/root/.trimora/<app>.db` back **before**
   the first deploy if you want to keep the same passwords (or let it generate new ones), `deploy-laravel.sh <app>
   --no-migrate`, then `restore-database.sh <app> <dump> --yes`, extract the files archive into the app folder,
   `setup-nginx-app.sh`, switch DNS, `setup-ssl.sh`.
3. Terminate the AWS instance and delete its volume and any Elastic IP.

## Not tested from this repository

No AWS resource was created while writing this. Prices and free-plan rules are those published at the time of
writing (late 2025) and change; the Billing console is the source of truth.
