# Deploying Nearby on Google Cloud (free trial)

Google Cloud-specific steps for one Compute Engine server paid for by the **free trial credit** ($300 for 90 days for
new accounts). They end where [DEPLOY.md](DEPLOY.md) takes over: once the server has Docker, open ports and a domain
pointing at it, follow **First deploy** there. MongoDB stays on the server (no Atlas).

The plan: run a comfortable `e2-medium` (2 vCPUs, 4 GB) in Mumbai on the credit, and before the trial ends move to an
Oracle Always Free server ([DEPLOY-ORACLE.md](DEPLOY-ORACLE.md)) or a smaller setup (see "Before the trial ends").

## 0. Billing: what can and cannot cost money

- The free trial is a separate billing account with the credit on it. Google's trial terms say you are not charged
  when the trial ends unless you **activate a full (paid) account** yourself. Read the terms shown at sign-up to confirm.
  Do not click "Activate full account" / "Upgrade" if you want zero charges.
- Everything below is paid from the credit: the VM, its disk and its external IP address. Expect roughly $30–35 a
  month, so the credit lasts the 90 days with room to spare. Check **Billing → Reports** after the first few days.
- Create a budget alert anyway: **Billing → Budgets & alerts → Create budget**, amount $50, alerts at 50 / 90 / 100 %.
  Budgets only send e-mails; they never stop anything.

## 1. Create a project

1. Open the Google Cloud console and create a project, for example `nearby`.
2. **Compute Engine → VM instances**. The first visit asks you to enable the Compute Engine API: enable it and wait a
   minute.

## 2. Create the server

**Compute Engine → VM instances → Create instance**:

| Setting | Value |
|---|---|
| Name | `nearby` |
| Region / zone | `asia-south1 (Mumbai)`, any zone |
| Machine configuration | General purpose → **E2** → **e2-medium** (2 vCPU, 4 GB) |
| Boot disk → Change | **Ubuntu**, **Ubuntu 24.04 LTS** (x86/64, not "Minimal"), **Balanced persistent disk**, **30 GB** |
| Firewall | Tick **Allow HTTP traffic** and **Allow HTTPS traffic** |
| Networking | Leave the default network and an **ephemeral external IPv4** (made static in step 3) |

Leave everything else at its default (no GPU, no Spot/preemptible: a Spot VM can be stopped at any time). Click
**Create**.

The two firewall ticks open TCP 80 and 443 to the internet and nothing else. Do not open 5222, 5280, 8080 or
27017/27018: the production stack does not publish them.

Optional, for HTTP/3: **VPC network → Firewall → Create firewall rule**: name `allow-https-udp`, targets **Specified
target tags** `https-server`, source IPv4 ranges `0.0.0.0/0`, protocol **UDP** port `443`.

## 3. Make the IP address permanent

On Google Cloud an ephemeral address **changes when the VM is stopped and started**, which would break your domain.
Promote it to a static one:

**VPC network → IP addresses**, find the VM's external address (type "Ephemeral"), open its **⋮** menu → **Promote to
static IP address**, name it `nearby-ip`.

Note the address. If you ever delete the VM, release the static address too (**VPC network → IP addresses → Release**),
because an unused static address still costs credit.

## 4. Connect

The simplest way: on the VM instances page, click **SSH** next to the VM. A terminal opens in the browser, logged in
as your Google user, with sudo. No key files to manage.

(From your own terminal instead: install the Google Cloud CLI and run `gcloud compute ssh nearby --zone <zone>`.)

Google's Ubuntu image has no firewall of its own switched on, so there is nothing more to open on the server. Update it:

```bash
sudo apt-get update && sudo apt-get -y upgrade
sudo reboot        # then click SSH again
```

## 5. Install Docker

Docker's own apt repository:

```bash
sudo apt-get install -y ca-certificates curl git
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo usermod -aG docker "$USER"
exit               # close the SSH window and click SSH again so the group change applies
```

Check:

```bash
docker run --rm hello-world
docker compose version          # v2.24 or newer
```

## 6. Point your domain at the server

At your DNS provider, create an **A record** for the name you will use (for example `chat.example.com`) with the static
IP from step 3. Do not add an AAAA record (the VM has no IPv6 address by default).

With DuckDNS: create a subdomain and set its IP to the static IP.

Wait until it resolves, from your computer:

```powershell
nslookup chat.example.com
```

## 7. Deploy

Follow [DEPLOY.md → First deploy](DEPLOY.md#first-deploy) on the server, using your domain everywhere it says
`chat.example.com`:

- `SITE_ADDRESS`, `XMPP_DOMAIN` and `VITE_XMPP_DOMAIN` are your domain, `VITE_XMPP_MUC_DOMAIN` is `muc.` + your domain
  (it needs no DNS record), and `VITE_XMPP_WS_URL` is `wss://<your domain>/ws-xmpp`.
- If the GitHub repository is private, add a read-only **deploy key** (an SSH key made on the server, added under the
  repository's Settings → Deploy keys) and clone with the `git@github.com:` address.
- Edit `.env` with `nano .env`; generate each secret with `openssl rand -hex 32`.
- The first `up -d --build` compiles geo_service and the web client: allow 10–15 minutes on an e2-medium.

Then check:

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml ps                  # all healthy
docker compose -f docker-compose.yml -f docker-compose.prod.yml logs web | grep -i "certificate obtained"
curl -sI https://chat.example.com | head -1                                         # HTTP/2 200
```

Open `https://<your domain>` on your phone, pick a name and allow location.

## 8. Running it

- **Restarts**: every service has `restart: unless-stopped` and Docker starts on boot, so the stack comes back after a
  reboot or a Google maintenance restart on its own.
- **Updates**: Ubuntu installs security updates automatically; reboot now and then. To deploy a new version, see
  [DEPLOY.md → Updating](DEPLOY.md#updating).
- **Disk snapshots** (optional, uses a little credit): **Compute Engine → Snapshots → Create snapshot** of the boot disk.

## Before the trial ends: moving the data

Keep an eye on the trial's end date (**Billing → Overview**). When the trial ends, Google stops the VM; move before
that. The app data lives in three Docker volumes: `chaterl_mongo_data` (profiles, places, reports), `chaterl_pg_data`
(XMPP accounts) and `chaterl_mim_data`. Message history is deleted after 24 h by design.

On the old server, stop the stack and pack the volumes:

```bash
cd ~/nearby
docker compose -f docker-compose.yml -f docker-compose.prod.yml down
for v in chaterl_mongo_data chaterl_pg_data chaterl_mim_data; do
  docker run --rm -v "$v":/data -v "$PWD":/backup alpine tar czf "/backup/$v.tgz" -C /data .
done
```

Copy the three `.tgz` files and your `.env` to the new server (for example with `scp`, or download and upload them
through the browser SSH window's menu). Keep `.env` private.

On the new server, after cloning the repository and placing `.env` in it, restore before the first start:

```bash
for v in chaterl_mongo_data chaterl_pg_data chaterl_mim_data; do
  docker volume create "$v"
  docker run --rm -v "$v":/data -v "$PWD":/backup alpine sh -c "tar xzf /backup/$v.tgz -C /data"
done
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --build
```

Then point the DNS record at the new server's IP. Users keep their names, because the accounts moved with the data.
Do not rerun the places seed: it is already in the restored MongoDB data.

Afterwards, on Google Cloud delete the VM **and** release the static IP (step 3), so nothing keeps using credit.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| The site does not load and `curl -sI http://<ip>` times out | The "Allow HTTP/HTTPS traffic" boxes were not ticked: edit the VM and tick them |
| Caddy logs `challenge failed` or `no such host` | The DNS record does not point at the static IP yet, or port 80 is closed |
| The site worked, then stopped after a VM restart | The IP was still ephemeral and changed: do step 3 and update DNS |
| The site loads but cannot connect to chat | `VITE_XMPP_WS_URL` is wrong; it is built into the web image, so fix `.env` and run `up -d --build` again |
| A service is not healthy | `docker compose -f docker-compose.yml -f docker-compose.prod.yml logs --tail 100 <service>` |
