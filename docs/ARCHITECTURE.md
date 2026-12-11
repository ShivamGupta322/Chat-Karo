# Architecture

## System diagram

```
┌──────────────────────────── Browser ────────────────────────────┐
│ React + TS (Vite)                                                │
│  geo/  (Geolocation API, hysteresis)   xmpp/ (Strophe.js client) │
│  state/ (Zustand)   components/  pages/   Leaflet map            │
└───────┬───────────────────────────────────────────┬──────────────┘
        │ HTTPS  /api/*  (JSON, JWT)                │ WSS /ws-xmpp (XMPP over WebSocket, RFC 7395)
        ▼                                           ▼
┌──────────────────────┐   admin API     ┌──────────────────────────┐
│ geo_service          │ ──────────────► │ MongooseIM 6.x           │
│ Erlang/OTP + Cowboy  │ (GraphQL admin) │ c2s, mod_muc, mod_mam,   │
│ cells, rooms, places,│                 │ mod_websockets, presence │
│ rate limits, mod.    │                 └────────────┬─────────────┘
└──────────┬───────────┘                              │
           ▼                                          ▼
┌──────────────────────┐                 ┌──────────────────────────┐
│ MongoDB 7            │                 │ PostgreSQL 16            │
│ rooms, places,       │                 │ XMPP users, roster,      │
│ profiles, reports    │                 │ MAM message archive      │
└──────────────────────┘                 └──────────────────────────┘
```

In production a reverse proxy (Caddy or nginx) terminates TLS and routes `/api` → geo_service,
`/ws-xmpp` → MongooseIM, `/` → static web build.

## Why this split

- **MongooseIM owns XMPP**: auth, connections, MUC, presence, delivery, archive. We configure it, not fork it.
- **MongooseIM uses PostgreSQL** for its internals because MongoDB is not one of its supported backends
  (see DECISIONS.md ADR-002). This keeps us on well-trodden paths.
- **geo_service owns the product logic**: location → cell → room, room lifecycle, places, moderation.
  This is where the custom Erlang lives and is the main portfolio showcase.
- **MongoDB owns app data** where its document model, `2dsphere` and TTL indexes fit naturally.

## Key flows

### Login
1. Client `POST /api/session {nickname}` (ADR-017). geo_service validates the nickname, reserves it in
   `profiles` (the unique case-insensitive index is the claim), generates a random localpart `u<32 hex>` and a
   random password `xp1_…`, registers that account in MongooseIM through the admin GraphQL API (a real rdbms user,
   SCRAM-hashed there), activates the profile and returns `{nickname, jid, xmpp_password, token, token_type,
   expires_in}` once. The token is a 1 h HS256 JWT for geo_service only. The client keeps `{jid, xmpp_password}`
   as its long-lived device credential. Renewal is `POST /api/session/renew {jid, xmpp_password}` (built in 3e-1, ADR-019): the shape, then
   an active profile, then the admin `checkPassword`, then a fresh token; every credential failure is one 401. A lost device
   is a new identity.
2. Client connects to `wss://…/ws-xmpp` with Strophe.js and authenticates (SASL) with `jid` + `xmpp_password`.
3. Client side (3e-2, ADR-019): the device credential `{v:1, jid, xmppPassword, nickname}` is stored in `localStorage`
   (`nearby.identity.v1`, only by `api/deviceCredential.ts`) **before** the client connects, so a crash after the
   account exists cannot orphan it. The JWT is memory-only: it never reaches storage, Zustand or the console.
4. On reload the stored credential connects XMPP and renews the token in parallel, before the first render, so there is
   no flash of the Welcome page. A first-time visitor sees the nickname form; "Sign out" keeps the credential and shows
   "Continue as X"; "Start over" asks first (an `alertdialog`) and is the only thing that deletes it.
5. A token manager (`api/tokenManager.ts`) renews at 80% of `expires_in`, single-flights renews and backs off
   5, 10, 20, 30 s (or the server's `retry-after`, whichever is longer), never while offline and at once on the
   window `online` event. A renew failure never disconnects XMPP: a 401 only shows a notice with "Start over".
   `/api/locate` (3e-3) calls it through `withToken`.
6. The MUC nick is the profile nickname, not the localpart (`u<32 hex>` is 33 characters, over the 32-character nick limit).

### Locate & join
1. Client gets a fix from `navigator.geolocation.watchPosition` and turns it into a precision-7 cell with `cellFor`; the raw fix is discarded inside `geo/`.
2. On a committed cell change (the ADR-013 triggers, plus a retry after an error) `geo/roomAssigner` posts `{lat, lng}` = **the centre of that cell** (never the raw fix) through `api/locate.ts` and `withToken` (JWT auth), and aborts any earlier request (ADR-019 D3).
3. geo_service (Phase 3d implements validation, the cell, the rooms upsert and the reply; Phase 3f adds the room access step below; Phase 4b adds the rate limit and the jump check; place names come from `/api/places`):
   - validates input (lat ∈ [-90,90], lng ∈ [-180,180], accuracy sane);
   - **Phase 4b (ADR-026):** takes a token from the user's bucket (`geo_rate:take_user/2`, 429 + `retry-after` when empty, before the body is read) and, after validation, checks the move against the user's *last accepted cell and its time* (`geo_rate:check_move/2`, 409 `implausible_move` + `retry-after`; a lock-free pre-check before any Mongo or MongooseIM call, repeated under the user's lock in `geo_room_access:assign/3`; the row is written by `geo_rate:accept_move/2` right after the grant succeeded). Both run in the request process against `geo_rate`'s public ETS table, are total and fail open, and never log;
   - encodes geohash at the range's precision; computes the room JID;
   - upserts the `rooms` document; returns `{cell, precision, range, room_jid}`.
   - **discards lat/lng.**
   - **Phase 3f (ADR-020): makes the caller a `member` of the cell's members-only room before answering 200** (`geo_room_access:grant/3`, 8 s deadline): one admin call when the room is loaded, otherwise create (as the room-owner account), configure, owner leaves, set member. MongooseIM unavailable or too slow is 503, any other failure 500.
   - **Phase 3f-2 (ADR-021): `geo_room_access:assign/3` wraps the grant in a per-user lock (`geo_membership`) and, after a successful grant, sets the affiliation of the user's previous cell room(s) to NONE (best effort, before the 200)**: the room kicks the user with status 321, the client treats that as part of moving. A revoke failure never changes the answer; it is retried on the user's next locate. No lock within the deadline is 503.
   - **Phase 3f-3 (ADR-022): every room load (`geo_room_access:load_room/3`, slow path of a grant or a revoke) casts `geo_reconcile:room_loaded/1`**, so memberships that stayed in the database while the room was unloaded are reconciled within seconds; the cast is never waited for and does not slow the 200.
4. The client validates the answer (shape `r_` + 26 base32 characters `@<muc domain>`, ADR-023) and joins `room_jid/nick` through `useAreaRoom` (it never creates a room; a join refused with `registration-required`/`not-allowed` locates once more and rejoins once, then offers "Try again": `useAccessRecovery`, ADR-020); it leaves the old room only after the new assignment has arrived. On failure or location loss it leaves and shows why (retry button, automatic backoff).

### Moving
Client-side `geo/` applies hysteresis (ADR-024): the first device fix, the first dev pick and "Use my real location" switch
at once. After that, `/api/locate` is called only when a fix is at least a margin outside the committed cell
(`max(25 m, min(accuracy, 100 m))`) and its cell stays the candidate for 10 s; a different candidate restarts the dwell, and
fixes with accuracy above 1000 m never switch by themselves (they offer "Switch to my new area"). The panel says
"Moving into Area X…" during the dwell and "You entered Area X." for 10 s after the switch. There is no heartbeat locate: the client
locates only when the cell changes, and the server keeps the membership of a user who is still in the room because expiry (slice 4c, ADR-027) reads the room's occupancy and never expires an occupant. The server rate-limits regardless (slice 4b, ADR-026): a client that moves faster than 100 m/s after a quantisation allowance gets 409 `implausible_move`; it leaves the old room, shows "too far" and retries by itself at `retry-after`. A room the client left itself (`room-left` reason `self`) is rejoined
automatically when it becomes the desired room again (for example walking back after a refused jump, or an outage that
recovers into the same room); a room it was removed from (kick, ban, 321, disconnect) still waits for "Join again".

### Messaging
Pure XMPP: `groupchat` messages to the room JID; MongooseIM fans out. History via MAM (MUC archive),
limited to 24 h by query and by the hourly `mam_purge` Compose service (ADR-004, ADR-029).

## Room naming

```
r_<26 base32 chars>@muc.<domain>      r_ + base32lower(first 130 bits of HMAC-SHA256(ROOM_NAME_SECRET, "nearby-room/v1:" + precision + ":" + geohash))
e.g.  r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost   (test-key example; your name depends on ROOM_NAME_SECRET)
```

Room names are opaque (ADR-023): nobody who sees a name can tell its cell, and nothing in geo_service parses a name back into a cell (only `geo_room_name` computes them; guards are format checks). The key is the whole secret. The client never builds names: geo_service answers with `room_jid` and the client only checks its shape and domain. The lobby keeps its name.

## geo_service (Erlang/OTP)

### Supervision tree

```
geo_service_sup (one_for_one)
├── geo_mongo_sup (rest_for_one)   # everything the mongodb driver needs; the driver app itself is never started
│   ├── mongo_id_server       # driver ETS/id owner
│   ├── mc_worker_pid_info    # driver ETS owner
│   ├── mc_pool_sup           # = geo_mongo_pool_sup: simple_one_for_one, TEMPORARY pool children (ADR-016 quirk 9)
│   ├── geo_mongo             # mongodb-erlang topology (registered geo_mongo_topology)
│   └── geo_mongo_probe       # pings Mongo every 5 s, publishes up/down in ETS (readiness), reaps abandoned heartbeat connections
├── geo_rate                  # owns the public ETS table geo_rate: token buckets, last accepted cell per user, counters; sweeps it (ADR-026)
├── geo_membership            # owns ETS table: user JID → {current cell room, pending revokes, active_ms}, capped at membership_max_rows; per-user lock for /api/locate (ADR-021, ADR-027)
├── geo_reconcile             # membership reconciliation: sweep on start / after a geo_membership restart / every 15 min, per room on load (ADR-022); expiry tick and expire units (ADR-027)
├── geo_account_cleanup       # delayed removeUser for sign-up orphan accounts after a failed registration (ADR-027 addendum, 4c-2)
├── geo_room_janitor          # idle room retirement: every 10 min, rooms nobody located into for 24 h and nobody is in are deleted (Mongo doc, then MUC room + MAM) (ADR-025, ADR-028)
└── geo_http                  # Cowboy listener (ranch) — handlers are short-lived per request
```

**Status (Phase 3b):** `geo_mongo_sup` and `geo_http` exist under `geo_service_sup` (one_for_one, intensity
5 / period 10, started in that order); `geo_mongo_sup` (rest_for_one, intensity 5 / period 10) holds the driver's service
processes, the topology and the readiness probe. The `mongodb` driver is an included application (loaded and shipped,
never started), so its own supervision tree is replaced by ours and pool children are temporary; the other
`geo_service_sup` children arrive in later slices (`geo_membership` arrived in 3f-2). Mongo may be down at boot: the app
still starts (degraded), `/api/ready` answers 503 and the driver reconnects by itself (ADR-016). The listener is embedded with `ranch:child_spec/5` (`cowboy_clear` protocol), so it lives
under our supervisor and a crash restarts it; `cowboy:start_clear/3` is deliberately not used. JSON is encoded
with OTP's stdlib `json` (OTP 27+, pinned 28.4.2; see ADR-015). `geo_config` is the only module that reads the application
environment: `GEO_HTTP_IP` / `GEO_HTTP_PORT` and the `MONGO_*` variables flow in through `config/sys.config.src` and are validated at
start. A bad value stops the application and logs only the key name. A logger filter (`geo_log_redact`) is installed
before the supervisor and replaces the Mongo password, the MongooseIM admin password (and its base64 form in the
`Authorization` header) and the JWT secret with `[REDACTED]` in every log event. Two patterns also catch secrets minted at
run time: XMPP passwords (`xp1_` + 32 characters) and JWT-shaped strings.

**Status (Phase 3c):** `POST /api/session` is live. `inets` (OTP `httpc`; its own non-queuing profile since 3f-2, ADR-021) is the
admin API client. New environment keys, validated by `geo_config:session/0` (key name only in errors): `JWT_SECRET`
(32..512 printable ASCII, at least 10 distinct characters, not starting with `change-me`), `XMPP_DOMAIN`,
`MONGOOSEIM_ADMIN_URL` (http only), `MONGOOSEIM_ADMIN_USER`, `MONGOOSEIM_ADMIN_PASSWORD`. `/api/ready` does not depend on
the admin API: a MongooseIM outage only makes session requests answer 503. The request runs in the Cowboy request
process (no gen_server). Rate limiting is deferred (Phase 4 and 6 in the roadmap).

**Status (Phase 3d):** `POST /api/locate` is live (ADR-018). Auth is the JWT alone (header `Authorization: Bearer`, parsed by
`geo_http_auth`; no profile lookup, no query-string tokens). There is no rate limit, no impossible-jump check and no
`geo_room` process yet (Phase 4); `accuracy` is validated and ignored; the MUC domain is derived as `muc.<XMPP_DOMAIN>`
(`geo_config:muc_domain/1`, no new env var). The handler runs everything after body decoding inside one try/catch that
replies 500 and logs only `geo_crash:summary/3` (class, atom reason, frame arities), so a crash cannot put the position into
Cowboy's error line or a crash report (a deliberate, narrow exception to let-it-crash). `geo_log_redact` adds a backstop that
masks `lat`/`lng`/`lon`/`latitude`/`longitude`/`accuracy` values in maps and in JSON text; it cannot catch bare floats anywhere
(e.g. stack arguments or exception reasons), so the try/catch is the guarantee. The rooms document holds four keys, no location (ADR-023).

**Status (Phase 3e-1):** `POST /api/session/renew` is live (ADR-019). The handler checks the credential shape, then requires an ACTIVE
profile in Mongo, and only then asks MongooseIM (`checkPassword`, selecting only `correct` because the admin API echoes
passwords in other fields; an unknown account is `user_does_not_exist` and also answers 401). Like `/api/locate`, everything after
decoding runs in one try/catch that logs only a sanitised summary, because the body holds a live credential. No rate limit yet
(Phase 4). The client switch (device credential, token manager, Welcome page, locate flow) is designed in ADR-019 and lands in
3e-2 and 3e-3.

**Status (Phase 3f):** MUC rooms are created only by geo_service (ADR-020). `mod_muc` has `access_create = "muc_create"` allowing only the
room-owner account (`XMPP_ROOM_OWNER`, default `nearby-rooms`, registered lazily) and `default_room` options members-only, not public, not
listed, no private messages, no occupant queries, no subject changes, no invites. `geo_room_access` (no processes) runs the admin calls under
one deadline; `geo_http_locate` receives the admin client and the room-owner name, and accepts only `u`+32-hex subjects. Stored room options
override `default_room`, so the slow path re-applies the constant config (`geo_xmpp_admin:room_config/0`). After a MongooseIM restart rooms are
unloaded and joins get `not-allowed` until a locate loads them (`dev-seed.sh` does it for the lobby). Residuals (disco after restart, occupant
counts, existence oracle) stay until opaque room names (slice 3g).

**Status (Phase 3f-2):** moving revokes the old room (ADR-021). `geo_membership` (supervised gen_server, started before `geo_http`) owns the ETS table
`geo_membership` (`{UserJid, Current, Pending}` in 3f-2; `{UserJid, Current, Pending, ActiveMs}` from 4c, protected, read in the caller) and a per-user lock (FIFO, at most 4 waiters, holder monitored; different users
never block each other). `geo_room_access:assign/3` runs acquire, grant, settle, revoke each (`geo_xmpp_admin:set_none/4`; an unloaded old room is loaded
first), requeue failures, release, all under the locate's 8 s deadline. `revoke/3` only touches `g<5..7>_<geohash>` rooms of the MUC domain, never the lobby.
The owner process never logs, wraps its callbacks so an exit reason is a bare atom, and implements `format_status/1` (counts only), because its state links users to
rooms. Residual closed in 3f-3 (ADR-022): a geo_service restart forgets the table, reconciliation rebuilds it. The web client maps the
room's 321 presence to `room-left` reason `removed` ("Moving you to your new area's chat…" without a button while a new room is pending, otherwise "Join again").

**Status (Phase 3f-3):** membership reconciliation (ADR-022). `geo_reconcile` (supervised gen_server, child between `geo_membership` and `geo_http`) runs a sweep `reconcile_start_delay_ms` (default 5 s) after start and after a `geo_membership` restart: `listRooms` as the room owner (loaded rooms only), then for every cell room `listRoomAffiliations`, and per `member` under that user's lock: tracked here keep, tracked elsewhere revoke, untracked and in the room adopt (`geo_membership:adopt/2`), untracked and not in the room revoke, occupancy unknown skip. Rooms geo_service loads later are reconciled the same way (queue of at most 4096 rooms, one admin call at a time, 20 ms apart, 4 s per member unit, exponential backoff when MongooseIM is down). The lobby, foreign rooms and the room owner are never touched. Startup and `/api/ready` never wait for it. It logs counts and atoms only (`reconcile_done`, `reconcile_deferred`, `reconcile_failed`, `reconcile_queue_full`) and implements `format_status/1`.

**Status (Phase 3g):** room names are opaque (ADR-023). Every cell room is `r_` + 26 base32 characters of HMAC-SHA256(`ROOM_NAME_SECRET`, cell), computed only by `geo_room_name`; geo_service refuses to start without the key (`bad_config room_name_secret`; it must differ from `JWT_SECRET`) and the key is a redaction secret, never in the session handlers' config. The rooms document is `{_id, precision, createdAt, lastActiveAt}` (no geohash, no centre; `center_2dsphere` dropped). The cell guards of ADR-021/022 are format checks. Remaining residuals (spoofing through `/api/locate`, past-visitor occupant-count monitoring, IQ restore bypassing the reconciler) are listed in ADR-023.

**Status (Phase 4b):** `geo_rate` (ADR-026) is a supervised gen_server between `geo_mongo_sup` and `geo_membership` that owns the public ETS table `geo_rate`; the request processes read and write it with atomic `ets` calls, so a check never calls a process and never waits. Per-user locate bucket (10, one per 5 s), per-client-IP session bucket (10, one per minute) and renew bucket (20, one per 6 s), as GCRA over monotonic milliseconds (which are negative: 0 never means empty). The impossible-jump check compares the new cell's centre with the user's last accepted cell and time (haversine; allowance = half the sum of the two cell diagonals; 100 m/s; skipped after 1 h) and runs twice: lock-free before Mongo, and under the user's lock in `geo_room_access:assign/3`. Keys are HMAC-SHA256 pseudonyms under a per-boot key kept in the table; a sweep every 60 s bounds the table, `rate_max_rows` caps it (fail open), a restart empties it (fail open). `GEO_TRUSTED_PROXIES` is validated by `geo_config:rate/0`; empty in dev. Logs: `rate_summary` (integers) and `rate_table_full` only.

**Status (Phase 4d-1):** idle room retirement (ADR-028). `geo_room_janitor` runs every `room_janitor_interval_ms` (10 min): at most 50 rooms whose `lastActiveAt` is older than `room_idle_ms` (24 h), one at a time, 20 ms apart. A room with occupants (other than the owner) is touched and kept. Otherwise its Mongo document is deleted only if still idle (a locate in between keeps it), then the MUC room is destroyed with `deleteRoom` (affiliations and MAM go with it; an unloaded room is loaded first). If `deleteRoom` fails the document is put back and the next pass retries. A revoke that finds a room unloaded and without a Mongo document now counts as done (`geo_room_access`), so a retired room is never loaded again just to revoke; a locate into the cell recreates both. The `lastActiveAt_ttl` index (7 days) stays as a backstop. Ops hook: `geo_room_janitor:run_now(IdleMs)`. Logs: `room_janitor_done` (counts), `room_janitor_deferred`, `room_retire_failed` (step and reason atoms).

**Status (Phase 4c):** membership lifecycle (ADR-027). Every `geo_membership` row carries `active_ms` (monotonic ms of the last locate, adoption or an expiry check that found the user in the room). `geo_reconcile` runs an expiry tick every `membership_expiry_tick_ms` (60 s): rows idle for `membership_expiry_ms` (30 min) or with pending revokes are queued as `{expire, User, Room, Cutoff}` units (at most 512 per tick) on the same queue as the room units. Under the user's lock a unit retries pending revokes, then reads the room's occupants: an occupant is kept and refreshed, a non-occupant is revoked and forgotten, an unloaded room is forgotten without loading it, a read error skips (never revokes blind). Above `membership_max_rows` the oldest rows are queued as forced units (window skipped, occupancy still read) and `membership_table_full` is logged once per tick. After each sweep the next one is armed `reconcile_sweep_interval_ms` (15 min) later, which bounds the IQ-restore residual of ADR-023. Timer messages carry a tag so a re-armed timer's stale message is ignored. MongooseIM `mod_ping` is 30/15 s: a silent client is killed at 60 s instead of 124 s. Ops hook: `geo_reconcile:expire_now(WindowMs)`. Logs: `membership_expiry_done` and `membership_table_full` (atoms and integers).

`geohash` API (pure; no logging, no processes; matches `web/src/geo/geohash.ts`):

| Function | Returns |
|---|---|
| `encode(Lat, Lng, Precision)` | `{ok, Hash}` or `{error, invalid_precision \| lat_out_of_range \| lng_out_of_range}` (precision checked first; never raises) |
| `bounds(Hash)` | `{ok, #{south, west, north, east}}` or `{error, invalid_geohash}` |
| `centre(Hash)` | `{ok, {Lat, Lng}}` (cell centre) or `{error, invalid_geohash}` |
| `neighbour(Hash, Dir)` | `{ok, Hash2}` or `{error, invalid_geohash \| beyond_pole}`; `Dir` is `n ne e se s sw w nw` |
| `neighbours(Hash)` | `{ok, #{Dir => Hash2}}`; directions past a pole are omitted; longitude wraps at ±180 |

### Modules

| Module | Responsibility |
|---|---|
| `geo_service_app` / `geo_service_sup` | Application start, top supervisor |
| `geo_mongo_sup` | rest_for_one supervisor for the driver's service processes, the topology and the probe |
| `geo_mongo_pool_sup` | Registered as `mc_pool_sup`; simple_one_for_one with temporary poolboy children (replaces the driver's transient one) |
| `geohash` | Pure encode/decode/neighbours — fully unit-tested, property-tested |
| `geo_cell` | Pure: range → precision, point → cell (no room names, no stored location) |
| `geo_room_name` | Pure: opaque room names `r_` + 26 base32 chars (HMAC-SHA256 under `ROOM_NAME_SECRET`), `room_id/2`, `room_jid/3`, format guards `is_room_id/1`, `is_room_jid/2` (ADR-023) |
| `geo_mongo` | Driver topology child spec, `ready/0`, `ping/0`, `update_one/4`, `find_one/3`, write-result classification |
| `geo_mongo_probe` | gen_server owning the `geo_mongo_status` ETS table (up/down), probes every 5 s, reaps abandoned heartbeat connections |
| `geo_mongo_reaper` | Pure: finds the driver monitor's abandoned heartbeat `mc_worker` processes and picks those older than 30 s (ADR-016 quirk 10) |
| `geo_log_redact` | Logger primary filter that redacts the configured secrets plus run-time patterns (xp1_ passwords, JWTs) and, as a backstop, coordinate-named map values and JSON text |
| `geo_rate` | Supervised gen_server owning the public `geo_rate` ETS table; `take_user/2`, `take_ip/3`, `check_move/2`, `accept_move/2` run in the request process (total, fail open, never log); pure `gcra/3`, `pseudonym/2`; sweeps expired rows, logs `rate_summary` / `rate_table_full` (integers only); `format_status/1` reduces the state to a row count; the only writer of the table (ADR-026) |
| `geo_move` | Pure impossible-jump arithmetic: `verdict/4` (ok, or reject with the time to wait), haversine `distance_m/2`, `diagonal_m/1`; inputs are geohashes and times, no coordinate leaves it (ADR-026) |
| `geo_client_ip` | Pure client-IP resolution: peer, trusted proxies and `X-Forwarded-For` (`resolve/3`), `bucket_key/1` (IPv4, IPv6 /64), `parse_cidrs/1`, `in_any/2` (ADR-026) |
| `geo_config` | The only reader of app env; validates `http_ip` / `http_port`, the `mongo_*` keys, `session/0` (JWT secret, XMPP domain, admin API) and `rate/0` (limits, jump parameters, `GEO_TRUSTED_PROXIES`) |
| `geo_http` | Embedded ranch listener and routes |
| `geo_http_reply` | JSON replies and security headers |
| `geo_http_*` | Cowboy handlers: `health`, `ready`, `not_found`, `session`, `session_renew`, `locate`, `places`, `report` |
| `geo_http_session` | `POST /api/session`: body read, then one guarded section (nickname check, account creation, reply); logs only `session_crashed` (sanitised summary); never the body or the generated password |
| `geo_http_session_renew` | `POST /api/session/renew`: body read, then one guarded section (credential check, token, reply); logs only `renew_crashed` (sanitised summary); never the body |
| `geo_http_locate` | `POST /api/locate`: auth, body read, then one guarded section (cell, rooms upsert, reply); logs only `locate_crashed` / `locate_store_failed` |
| `geo_http_auth` | Pure Bearer-header parsing and token check (never cowlib, never logs) |
| `geo_locate` | Pure: validates the locate body (keys, types, range, accuracy, bounds) and builds the response; errors are bare atoms |
| `geo_crash` | Pure: reduces a caught exception to class, atom reason and `{M,F,Arity,Line}` frames, never argument values |
| `geo_http_json` | Reads a small JSON-object body: content type, size cap, decoding |
| `geo_auth` | Pure HS256 JWT issue/verify (HS256 only, constant-time signature check before the payload is parsed) |
| `geo_nickname` | Pure nickname rules and the reserved list |
| `geo_session` | Creates a session (reserve the nickname, register the XMPP account, activate, issue the JWT, roll back on failure) and renews one (`renew/3`: credential shape, active profile, admin `checkPassword`, JWT) |
| `geo_xmpp_admin` | MongooseIM admin GraphQL client (`registerUser`, `removeUser`, `checkPassword`, and for MUC: `setUserAffiliation` MEMBER and NONE, `createInstantRoom`, `changeRoomConfiguration`, `exitRoom`, and the reads `listRooms`, `listRoomAffiliations`, `listRoomUsers` for ADR-022); constant documents, per-call timeout; own `httpc` profile `geo_xmpp_admin` (no keep-alive queue, 8 sessions; started in `geo_service_app`, ADR-021). Never logs bodies |
| `geo_room_access` | `assign/3` (what `/api/locate` calls): lock, `grant/3`, settle, revoke the previous room(s), requeue failures, release; `grant/3`: makes a user a `member` of a cell room before `/api/locate` answers (fast path 1 call; slow path create, configure, exit, set member); `revoke/3`: sets a cell room's affiliation to NONE (loads the room first when needed; refuses non-cell rooms by format, `geo_room_name:is_room_jid/2`); no processes; one deadline; logs atom-only `room_access_failed` / `room_revoke_failed` / `membership_tracking_failed` |
| `geo_membership` | Supervised gen_server owning the user to current-room ETS table and the per-user locate lock (`acquire/2`, `release/1`, `settle/2`, `requeue/2`, `current/1`, `adopt/2`, guarded `refresh/2`, `prune_pending/2`, `forget/2`, caller reads `entry/1`, `expiry_candidates/2`, `size/0`, `oldest/1`; `init/1` asks `geo_reconcile` for a sweep); pure `settle_entry/3`, `requeue_entry/3`; never logs user or room, `format_status/1` reduces the state to counts |
| `geo_account_cleanup` | Supervised gen_server (4c-2): `schedule/1` (cast) from `geo_session`'s register rollback when the immediate `removeUser` removed nothing; retries `removeUser` after each `account_cleanup_delays_ms` interval (+30 s, +120 s); logs `account_cleanup` with a result atom only; `format_status/1` shows the pending count |
| `geo_room_janitor` | Supervised gen_server (4d-1, ADR-028): every `room_janitor_interval_ms` reads at most 50 rooms with `lastActiveAt` older than `room_idle_ms` (`geo_store:idle_rooms/2`), one at a time: occupants (`geo_room_access:occupants/2`) → occupied rooms are touched and kept; else claim (`geo_store:delete_room_if_idle/2`) → `geo_room_access:delete_room/2` (loads an unloaded room first) → on failure `geo_store:restore_room/1`; pure `cutoff/2`, `verdict/3`; ops hook `run_now(IdleMs)`; logs `room_janitor_done` (counts) and `room_janitor_deferred`; `format_status/1` shows counts |
| `geo_reconcile` | Supervised gen_server: membership reconciliation on start, after a `geo_membership` restart and when a room is loaded (`request_sweep/0`, `room_loaded/1` casts; `sweep_now/0`, `expire_now/1` ops hooks); one queue of room units and expire units, periodic sweep, expiry tick (ADR-027); pure `decide/3`, `backoff_ms/1`, `expire_precheck/3`, `expire_verdict/1`; never logs user or room, `format_status/1` reduces the state to counts |
| `geo_store` | All MongoDB access: rooms (`touch_room/2,3` and `get_room/1` take an opaque room id) and profiles (`create_pending_profile/3`, `activate_profile/1`, `delete_profile/1`, `get_profile/1`), and the seeded places (`places_in/2`, the only function that takes a cell); reports later. Never coordinates |

### HTTP API (v1)

| Method | Path | Body → Response |
|---|---|---|
| POST | `/api/session` | `{nickname}` → `201 {nickname, jid, xmpp_password, token, token_type:"Bearer", expires_in:3600}`; errors `400 invalid_json / invalid_request / invalid_nickname`, `405`, `409 nickname_taken` (also for reserved names), `413`, `415`, `429 rate_limited` (+ `retry-after`; per client IP, burst 10 then 1 per minute, answered before the body is read), `503` (+ `retry-after: 5`), `500`. Body cap 1024 bytes. Never logged |
| POST | `/api/session/renew` | `{jid, xmpp_password}` → `200 {nickname, token, token_type:"Bearer", expires_in:3600}`; errors `400 invalid_json / invalid_request`, `401 invalid_credentials` (one constant body for every credential failure), `405`, `413`, `415`, `429 rate_limited` (+ `retry-after`; per client IP, burst 20 then 1 per 6 s), `503` (+ `retry-after: 5`), `500`. Body cap 1024 bytes. Never logged |
| POST | `/api/locate` | `Authorization: Bearer`, `{lat, lng, range?, accuracy?}` → `200 {cell, precision, range, room_jid}` (same bytes for a new and an existing room); errors `401` (+ `www-authenticate`), `400 invalid_json / invalid_request / invalid_location`, `405`, `409 implausible_move` (+ `retry-after`, at most 3600; the move is too fast for the time since the last accepted locate), `413`, `415`, `429 rate_limited` (+ `retry-after`; per user, burst 10 then 1 per 5 s, answered before the body is read), `503` (+ `retry-after: 5`; also when MongooseIM is unavailable or the 8 s room-access deadline passes), `500` (also on a room-access failure). Only `u`+32-hex subjects are accepted (any other subject: `401` `invalid_token`). Body cap 256 bytes. Never logged. `places` / neighbours come later |
| GET | `/api/rooms/nearby?cell=…` | → active rooms in neighbouring cells |
| POST | `/api/places` | `Authorization: Bearer`, `{cell}` → `200 {cell, places: [{name, kind}]}` (inside the cell, at most 5, most prominent first); errors `401`, `400`, `405`, `413`, `415`, `429` (per user, burst 20 then 1 per 3 s), `503` (ADR-031) |
| POST | `/api/report` | `{room_jid, message_id, reason}` → `204` |
| GET | `/api/health` | → `{status:"ok"}` (liveness: 200 whatever Mongo's state) |
| GET | `/api/ready` | → `200 {"status":"ready","mongo":"up"}` or `503 {"status":"unavailable","mongo":"down"}` (readiness; GET/HEAD only; used by the compose healthcheck) |

Errors: `{error: "<code>", message: "<human text>"}` with proper HTTP status.

## MongoDB data model

```js
// rooms — one per cell that has ever been active
{ _id: "r_nbb4vyrjjtcyurctiqll4i5p6l", precision: 7,   // opaque name (ADR-023): no geohash, no centre; test-key example, yours depends on ROOM_NAME_SECRET
  placeId: ObjectId | null, slowModeSec: 0,
  createdAt: ISODate, lastActiveAt: ISODate }
// indexes: lastActiveAt TTL (e.g. 7 days idle → removed)
// Phase 3g writes exactly: _id, precision, createdAt, lastActiveAt. placeId / slowModeSec arrive in
// Phase 5; readers must treat a missing placeId as null and a missing slowModeSec as 0.

// places — seeded points of interest
{ _id: "demo-library", seeded: true, name: "Central Library", kind: "library",
  location: { type: "Point", coordinates: [lng, lat] }, geohash: "u4pruyd" (precision 7), radiusM: 80 }
// indexes: location 2dsphere, geohash. Written by infra/mongo/seed-places.js; geo_service only reads them.

// profiles
{ _id: "u<32 hex> (random XMPP localpart)", nickname, state: "pending" | "active", createdAt,
  expiresAt (pending only: createdAt + 600 s) }   // status / blocked: later slices
// indexes: nickname_unique_ci (nickname, unique, collation en/strength 2),
//          expiresAt_ttl (expireAfterSeconds 0: orphaned pending reservations free their nickname)

// reports
{ _id, roomId, messageId, reason, createdAt }   // _id = HMAC(reporter, room, message); the reporter is not stored (ADR-033)
// indexes: createdAt TTL 30 days
```

All indexes are created by `infra/mongo/init-indexes.js`.

## Frontend (React + TypeScript)

**Why React + TS + Vite:** best ecosystem for XMPP (Strophe.js), maps (react-leaflet), and testing;
TypeScript makes the XMPP stanza layer much safer; Vite is fast and simple; widely recognised by recruiters.

```
web/src/
├── xmpp/        client.ts (connect, reconnect w/ backoff), muc.ts (join/leave/send), types.ts,
│                reconnect.ts (backoff + retry scheduler), lifecycle.ts (online/visible wake), socketClose.ts (close diagnostics),
│                mam.ts (MAM history query builder + result/fin parsers, pure)
├── geo/         geohash.ts (own encoder, no ngeohash), cell.ts (cellFor, cellCentre),
│                roomAssigner.ts (asks /api/locate for the room of a cell; framework-free), RoomAssignment.tsx (provider + useRoomAssignment),
│                placeDirectory.ts + Places.tsx (place names by cell, usePlaceNames),
│                useLocation.ts (watchPosition + Permissions API; state is a FixAssessment: cell + flags, never a point), useArea.ts (device cell + dev spot,
│                margin and dwell), hysteresis.ts (pure geometry, constants), useEnteredNotice.ts ("You entered" from the assignment),
│                DevLocationPicker.tsx (dev only), DevMap.tsx (dev only, lazy, the only Leaflet importer; shades the whole
│                cell, never the clicked point), DevMapBoundary.tsx (error boundary), decodeGeohashBounds/wrapLng in
│                geohash.ts, index.ts (the only public entry; coordinates never leave geo/;
│                hysteresis: ADR-024)
├── api/         the only place that makes network requests (a leaf: imports nothing from the rest of src/; lint-enforced):
│                http.ts (createHttp: the only fetch caller, timeout/abort, never throws), session.ts (create / renew,
│                response validation), tokenManager.ts (memory-only JWT, renew at 80%, getToken / withToken),
│                deviceCredential.ts and blockList.ts (the only browser-storage users), nickname.ts, identityRules.ts (shared shape rules),
│                locate.ts, places.ts (POST /api/locate, /api/places; imported only by geo/ and main.tsx, lint-enforced),
│                devIdentitySlot.ts (dev only: ?identity=<slot>), index.ts (public entry)
├── state/       Zustand stores: session, room, identity (nickname, intent, token status; never a password or token),
│                messages, presence; identityController.ts (device identity lifecycle, outside React), IdentityProvider.tsx,
│                useAreaRoom.ts (keeps the client in the one desired room); state/ cannot import geo/ (lint-enforced)
├── components/  MessageList (+ scrollAnchor.ts: keeps scroll position when earlier messages load above),
│                Composer, OccupantList, StatusPicker, AreaPanel, RangePicker, RoomMap, ReportDialog
└── pages/       Welcome (new / returning / connecting), Chat
```

State flow: `useLocation` (assesses each fix against the committed cell) → `useArea` (committed Cell, margin + dwell) → `roomAssigner` → `POST /api/locate` (cell centre) → validated `room_jid` →
`useAreaRoom` leave/join → stanzas → stores. WebSocket and EventSource exist only in `xmpp/strophe/` (lint-enforced).

## Security

- TLS everywhere outside the Docker network.
- JWT (1 h, HS256, claims iss/aud/sub/iat/exp/jti, no nickname) for geo_service; XMPP SASL for MongooseIM. The XMPP
  password is returned once and never logged; bodies of `/api/session` and of the admin API are never logged.
- No CORS: the client calls `/api/` same-origin (Vite proxy in dev, reverse proxy in production).
- Input validation at every HTTP handler; message length limits enforced in MongooseIM config + client.
- Rate limits (ADR-026): per-user locate and per-client-IP sign-up / renew token buckets, plus the impossible-jump check, in `geo_rate`; per-room slow mode and MongooseIM traffic shaping come later. The client IP is the TCP peer, or the right-most untrusted `X-Forwarded-For` hop when the peer is listed in `GEO_TRUSTED_PROXIES` (empty = ignore the header; only ever the reverse proxy's own address). Table keys are HMAC pseudonyms; no IP, user, cell or room is logged.
- No coordinates in logs, DB, or XMPP stanzas.
- MUC rooms are created only by geo_service through the room-owner account and are members-only, unlisted and hardened (ADR-020); never put a place name or cell in a room title or description.
- The admin client reaches the locate handler only for room membership; its bodies, the owner's random password, and a room JID together with a subject are never logged.

## Observability

- Structured logging via OTP `logger` (JSON formatter) in geo_service.
- `/api/health` (liveness) and `/api/ready` (readiness); MongooseIM metrics endpoint (Prometheus) if time allows.
