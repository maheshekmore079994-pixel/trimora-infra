# Oracle Cloud — creating the Always Free A1 VM

Target: **VM.Standard.A1.Flex, 2 OCPU, 12 GB RAM, Ubuntu 24.04 (aarch64), 50–100 GB boot volume**, in the home
region India West (Mumbai), inside the existing VCN `trimora-vcn`, public subnet.

## Cost statement (read before clicking Create)

| Resource | Free-tier status | Possible charges | Still free after trial credits? |
|---|---|---|---|
| A1.Flex compute, up to 4 OCPU + 24 GB total per tenancy | Always Free | None while the tenancy total stays ≤ 4 OCPU / 24 GB | Yes (Always Free, not trial) |
| Boot + block volumes, 200 GB total | Always Free | Charged above 200 GB total | Yes |
| Public IPv4 (ephemeral or reserved, 1 per instance) | Always Free | None | Yes |
| Outbound data, 10 TB/month | Always Free | Charged above 10 TB | Yes |
| VCN, subnets, internet gateway, security lists | Free | None | Yes |
| **Never create**: load balancer beyond the one free 10 Mbps flexible LB, NAT gateway, MySQL HeatWave/Autonomous DB beyond Always-Free shapes, block volume backups beyond 5 free, monitoring alarms beyond the free tier | | Recurring | |

Keep the tenancy as **Always Free** (do not upgrade to Pay-As-You-Go unless the owner decides so; on an upgraded
tenancy an accidental non-free shape *does* bill). On a Free Tier tenancy the console refuses paid shapes.

## "Out of capacity" in Mumbai AD-1

A1 capacity in Mumbai is scarce; the request is placed only when capacity is free. Do **not** work around it with a
paid shape (E-series/x86 are not Always Free except the two micro E2.1 instances, which are too small for this).

Options, in order:

1. **Retry the same request.** The console remembers the form; capacity frees up irregularly, most often at
   night IST and after month start. Mumbai has a single AD (`AD-1`), so there is no other AD to try.
2. **Script the retry with the OCI CLI** (free, runs on this PC). It attempts the launch every few minutes and
   stops at the first success. Nothing is created until a launch succeeds, and the shape is A1 Always Free.

   ```bash
   # once: install and configure the CLI (API key under Identity → My profile → API keys)
   pip install oci-cli && oci setup config
   # ids from the console: compartment, subnet (public), Ubuntu 24.04 aarch64 image for Mumbai
   export C=<compartment-ocid> SUBNET=<public-subnet-ocid> IMAGE=<ubuntu-24.04-aarch64-image-ocid>
   while true; do
     oci compute instance launch --compartment-id "$C" --availability-domain "<AD name, e.g. XXXX:AP-MUMBAI-1-AD-1>" \
       --shape VM.Standard.A1.Flex --shape-config '{"ocpus":2,"memoryInGBs":12}' \
       --image-id "$IMAGE" --subnet-id "$SUBNET" --assign-public-ip true \
       --display-name trimora-app-1 --ssh-authorized-keys-file ~/.ssh/id_ed25519.pub \
       --boot-volume-size-in-gbs 80 && break
     echo "$(date) no capacity, retrying in 5 min"; sleep 300
   done
   ```
   Stop the loop with Ctrl-C at any time; a failed launch creates nothing.
3. **Smaller first**: 1 OCPU / 6 GB is sometimes available when 2/12 is not. It runs AUSHVAN comfortably; the shape
   can be resized in place later (instance → Edit → shape) when capacity allows.
4. **Temporary fallback**: AWS (docs/AWS.md) — only to keep development moving, and only after the owner approves.

## Create the instance (console)

1. Compute → Instances → Create instance. Name `trimora-app-1`, compartment as agreed.
2. Image and shape → Change image → **Canonical Ubuntu 24.04** (the aarch64 build is selected automatically with
   A1) → Change shape → Ampere → **VM.Standard.A1.Flex**, 2 OCPU, 12 GB. The shape card must say *Always Free-eligible*.
3. Networking → existing VCN `trimora-vcn`, **public** subnet, *Assign a public IPv4 address*.
4. SSH keys → upload your public key (`~/.ssh/id_ed25519.pub`). Password login is never enabled.
5. Boot volume → 80 GB (counts toward the 200 GB free total). Leave in-transit encryption on.
6. Create. If it says *Out of capacity*, see above.

## Open ports (two layers on Oracle)

Both must allow a port, or the VM is unreachable:

1. **VCN security list** of the public subnet (Networking → VCN → Security Lists → Default): ingress rules
   `0.0.0.0/0 TCP 22`, `0.0.0.0/0 TCP 80`, `0.0.0.0/0 TCP 443`. Nothing else (no 3306, no 6379).
2. **Inside the VM**, Oracle's Ubuntu image ships iptables rules that drop everything but 22. `bootstrap-server.sh`
   enables UFW with 22/80/443; after it runs, make sure the legacy rules do not still block 80/443:

   ```bash
   sudo iptables -L INPUT --line-numbers | grep -n REJECT      # Oracle's reject-all rule, if present
   sudo iptables -I INPUT 5 -p tcp --dport 80  -j ACCEPT
   sudo iptables -I INPUT 6 -p tcp --dport 443 -j ACCEPT
   sudo netfilter-persistent save
   ```
   (`health-check.sh` confirms it; from outside use `curl -I -H "Host: aushvan.<domain>" http://<ip>/` — a plain `curl http://<ip>/` is closed without a reply on purpose by the catch-all site.)

## Bootstrap

```bash
ssh ubuntu@<public-ip>
sudo apt-get update && sudo apt-get install -y git
git clone https://github.com/maheshekmore079994-pixel/trimora-infra.git ~/trimora-infra
cd ~/trimora-infra && sudo ./scripts/bootstrap-server.sh
```

Then follow README "Deploying a Laravel application". Oracle's A1 is aarch64: every package used here (PHP from
ondrej PPA, MySQL 8, Redis, Node LTS) has arm64 builds, and Composer/npm dependencies of a Laravel app are
architecture-independent (mPDF, PhpSpreadsheet, etc. are pure PHP).

## Cloudflare in front

In Cloudflare DNS: `A aushvan.<domain> → <public-ip>`. Issue the Let's Encrypt certificate with the record set
to **DNS only**, then switch to **Proxied** and set SSL/TLS mode to **Full (strict)**. Never "Flexible" (the origin
would see plain HTTP and Laravel's secure cookies break). Cloudflare's free plan adds caching, DDoS protection and
a rate-limiting rule; the VM's nginx limits still apply underneath.

## Not tested from this repository

The launch loop and the iptables step above are written from Oracle's documented behaviour and have not been
executed by this repository (no VM existed while it was written). Run `health-check.sh` after bootstrap and report
anything it flags.
