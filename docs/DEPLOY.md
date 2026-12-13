# Deploying Nearby

One small Linux server (VPS) running Docker Compose, with Caddy in front for HTTPS (ADR-035). Everything runs from this
repository; only ports 80 and 443 are open to the internet.

## What you need

On Oracle Cloud's free tier? Start with [DEPLOY-ORACLE.md](DEPLOY-ORACLE.md). On a Google Cloud free trial? Start with
[DEPLOY-GCP.md](DEPLOY-GCP.md). Both set up the server, then send you back here.


- A VPS with 2 GB of memory or more, Docker Engine and the Compose plugin (v2.24 or newer, for `!reset`).
- A domain name, for example `chat.example.com`, with an `A` (and `AAAA`, if the server has IPv6) record pointing at the VPS.
- Ports 80 and 443 (TCP, and 443/UDP for HTTP/3) open in the server's firewall. Nothing else needs to be open.

## First deploy

1. Clone the repository on the server and create the environment file:

   ```bash
   git clone https://github.com/ShivamGupta322/Chat-Karo.git nearby && cd nearby
   cp .env.example .env
   ```

2. Edit `.env`. Every `change-me` must get a fresh value (`openssl rand -hex 32` for each secret; `JWT_SECRET` and
   `ROOM_NAME_SECRET` must differ). Then set the production values:

   ```bash
   SITE_ADDRESS=chat.example.com
   XMPP_DOMAIN=chat.example.com
   VITE_XMPP_DOMAIN=chat.example.com
   VITE_XMPP_MUC_DOMAIN=muc.chat.example.com
   VITE_XMPP_WS_URL=wss://chat.example.com/ws-xmpp
   VITE_MAP_TILE_URL=                   # dev only; never part of a production build
   ```

   `DEV_USER_PASSWORD` is not used in production. Do not run `infra/mongooseim/dev-seed.sh` there.

3. Start the stack:

   ```bash
   docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --build
   docker compose -f docker-compose.yml -f docker-compose.prod.yml ps    # all services "healthy"
   ```

   On first start Caddy asks Let's Encrypt for a certificate; this needs the DNS record and port 80.

4. Load your places (edit `infra/mongo/seed-places.js` first: the list in the repository is demo data):

   ```bash
   docker compose exec -T mongo mongosh --quiet chaterl /docker-entrypoint-initdb.d/seed-places.js
   ```

5. Open `https://chat.example.com`, pick a name and allow location.

Tip: `alias dc='docker compose -f docker-compose.yml -f docker-compose.prod.yml'` saves typing.

## Updating

```bash
git pull
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --build
```

A change to `infra/mongooseim/mongooseim.toml.tmpl` needs `... restart mongooseim`; a change to `infra/caddy/Caddyfile`
needs `... restart web`. A new index in `infra/mongo/init-indexes.js` is applied with
`docker compose exec -T mongo mongosh --quiet chaterl /docker-entrypoint-initdb.d/init-indexes.js`.

## Operating it

- **Reports** (ADR-033): read them daily, the reported message stays in the archive for 24 h only:
  `docker compose exec -T mongo mongosh --quiet chaterl --eval 'db.reports.find().sort({createdAt: -1}).forEach(printjson)'`
- **Removing an account**: delete its profile in MongoDB and unregister it with
  `docker compose exec -T mongooseim mongooseimctl account removeUser --user <u…>@<XMPP_DOMAIN>`.
- **Logs**: `docker compose logs --tail 200 <service>`. Caddy writes no access log, and its error lines are filtered:
  no client address and no request headers are kept (ADR-035).
- **Client addresses**: on a Linux server Caddy sees each visitor's real address, which geo_service uses for the
  per-address sign-up limit. Under Docker Desktop (Windows, macOS) every visitor appears as the Docker gateway, so all
  share one limit: fine for a local test, not for a public server.
- **Backups**: the volumes `chaterl_mongo_data` (profiles, places, reports) and `chaterl_pg_data` (accounts). Message
  history is deleted after 24 h by design, so there is nothing to keep there.
- **Sign-up limit**: MongooseIM holds at most `MIM_MAX_USERS` accounts (default 10000); beyond it sign-up answers 503.

## What the production overlay changes

| | Dev (`docker-compose.yml`) | Production (`+ docker-compose.prod.yml`) |
|---|---|---|
| Published ports | MongoDB 27018, XMPP 5280/5222, geo_service 8080 (localhost) | Caddy 80/443 only |
| Web client | Vite dev server | Static build in the `web` image, served by Caddy |
| TLS | none | Caddy, automatic Let's Encrypt certificate |
| X-Forwarded-For | ignored | trusted from Caddy's fixed address only |
| MongooseIM log level | warning | error |
| Account limit | none | 10000 |

Run dev or production on one machine, not both: they use different Docker network settings. To switch, run
`docker compose down` (add `-f docker-compose.prod.yml` when leaving production) first. Data volumes are kept.
