# Deploying Nearby on Oracle Cloud (Always Free)

Oracle-specific steps for one free Ampere (ARM) server. They end where [DEPLOY.md](DEPLOY.md) takes over: once the server
has Docker, open ports and a domain pointing at it, follow **First deploy** there. MongoDB stays on the server (no Atlas).

All images the stack uses are published for ARM (arm64): mongo 7, postgres 16, MongooseIM 6.2.1, erlang 28.4.2,
node 24 and caddy 2.10. geo_service and the web client are built on the server itself.

## 1. Create the server

In the Oracle Cloud console: **Compute → Instances → Create instance**.

| Setting | Value |
|---|---|
| Image | Canonical Ubuntu 24.04 (not "Minimal") |
| Shape | Ampere, `VM.Standard.A1.Flex`, 2 OCPUs and 12 GB memory (or whatever the Always Free limit shows) |
| Networking | Create a new virtual cloud network with a **public subnet**; tick **Assign a public IPv4 address** |
| SSH keys | Generate a key pair and **download the private key** (you cannot get it again) |
| Boot volume | The default (about 47 GB) is enough; the free allowance is 200 GB in total |

Look for the "Always Free-eligible" label on the shape and image before you click Create.

"Out of capacity" is common for free ARM servers. Try another availability domain in the same form, or try again later
(early morning often works). It does not mean anything is wrong with your account.

When it is running, note the **Public IP address** on the instance page. It stays the same while the instance exists
(stopping and starting keeps it; deleting the instance loses it).

## 2. Open ports 80 and 443 in Oracle's network

Oracle blocks everything except SSH (22) by default, in two places. This is the first.

**Instance page → Primary VNIC → Subnet → Security → the security list → Add Ingress Rules**, three rules, each with
source CIDR `0.0.0.0/0`:

| IP protocol | Destination port | Why |
|---|---|---|
| TCP | 80 | Let's Encrypt certificate check, and the redirect to HTTPS |
| TCP | 443 | The app (HTTPS and the chat WebSocket) |
| UDP | 443 | HTTP/3 (optional, but Caddy uses it when it can) |

Do **not** open 5222, 5280, 8080 or 27017/27018: the production stack does not publish them.

## 3. Connect and open the ports on the server

From your computer (PowerShell works; use the key you downloaded):

```bash
ssh -i path/to/ssh-key.key ubuntu@<public-ip>
```

Oracle's Ubuntu image also has its own firewall (iptables) that rejects new connections. Allow 80 and 443, and keep the
rules after a reboot:

```bash
sudo iptables -I INPUT -p tcp -m multiport --dports 80,443 -m conntrack --ctstate NEW -j ACCEPT
sudo iptables -I INPUT -p udp --dport 443 -m conntrack --ctstate NEW -j ACCEPT
sudo netfilter-persistent save
```

Do not run `ufw enable` or flush these rules: Oracle's image relies on them (they also protect the server's
metadata service).

Update the system while you are here:

```bash
sudo apt-get update && sudo apt-get -y upgrade
sudo reboot        # then ssh in again
```

## 4. Install Docker

Docker's own apt repository (it has ARM packages and a current Compose plugin):

```bash
sudo apt-get install -y ca-certificates curl git
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo usermod -aG docker "$USER"
exit               # log out and ssh in again so the group change applies
```

Check:

```bash
docker run --rm hello-world
docker compose version          # v2.24 or newer
```

## 5. Point your domain at the server

At your DNS provider, create an **A record** for the name you will use (for example `chat.example.com`, or the whole
domain) with the server's public IP. Do not add an AAAA record: the server has no IPv6 address unless you set one up.

With DuckDNS: create a subdomain (for example `nearby-chat.duckdns.org`) and set its IP to the server's public IP.

Wait until the name resolves to the server, from your computer:

```powershell
nslookup chat.example.com
```

Caddy cannot get a certificate until it does.

## 6. Deploy

Follow [DEPLOY.md → First deploy](DEPLOY.md#first-deploy) on the server, using your domain everywhere it says
`chat.example.com`:

- `SITE_ADDRESS`, `XMPP_DOMAIN` and `VITE_XMPP_DOMAIN` are your domain, `VITE_XMPP_MUC_DOMAIN` is `muc.` + your domain
  (it needs no DNS record), and `VITE_XMPP_WS_URL` is `wss://<your domain>/ws-xmpp`.
- If the GitHub repository is private, `git clone` needs access: add a read-only **deploy key** (an SSH key made on the
  server, added under the repository's Settings → Deploy keys) and clone with the `git@github.com:` address.
- Edit `.env` with `nano .env`. Generate each secret with `openssl rand -hex 32`.
- The first `up -d --build` compiles geo_service and the web client on the server: allow 10–15 minutes.

Then check:

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml ps                  # all healthy
docker compose -f docker-compose.yml -f docker-compose.prod.yml logs web | grep -i "certificate obtained"
curl -sI https://chat.example.com | head -1                                         # HTTP/2 200
```

Open `https://<your domain>` on your phone, pick a name and allow location.

## 7. Keep it free and running

- **No charges on a Free Tier account**: Oracle charges the card only after you click **Upgrade** to Pay As You Go.
  During the 30-day trial, anything beyond Always Free uses the trial credit, not the card; when the trial ends, paid
  resources are stopped and later deleted, and Always Free ones keep running. So: create only resources marked
  "Always Free-eligible", and stay within the A1 allowance shown under **Governance → Limits, Quotas and Usage**
  (A1 servers above the allowance are disabled when the trial ends).
- **Idle reclamation**: Oracle may reclaim Always Free servers that stay mostly idle for 7 days (low CPU, network and
  memory use), and a small chat app can look idle. Upgrading to Pay As You Go removes that rule but makes the card
  chargeable, and Oracle budgets only send alerts: they do not stop spending. To keep zero risk of charges, stay on the
  Free Tier, keep backups, and recreate the server if it is ever reclaimed.
- **Keep the account active**: Oracle keeps a free account as long as it was used in the last 60 days; sign in to the
  console now and then.
- **The stack restarts itself** after a reboot (every service has `restart: unless-stopped`, and Docker starts on boot).
- **Security updates**: Ubuntu installs security updates automatically (`unattended-upgrades`). Reboot now and then
  (`sudo reboot`); the stack comes back on its own.
- **Backups**: see [DEPLOY.md → Operating it](DEPLOY.md#operating-it). Copy them off the server; the free tier also has boot volume
  backups (Block Storage → Boot volumes → Create backup).

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| The site does not load at all, and `curl -sI http://<public-ip>` times out | Step 2 (security list) or step 3 (iptables) is missing |
| Caddy logs `challenge failed` or `no such host` | The DNS record does not point at the server yet, or port 80 is closed |
| The site loads but says it cannot connect to chat | `VITE_XMPP_WS_URL` is wrong; it is built into the web image, so fix `.env` and run `up -d --build` again |
| A service is not healthy | `docker compose -f docker-compose.yml -f docker-compose.prod.yml logs --tail 100 <service>` |
