# Roadmap

Solo build, phased so there's a working end-to-end demo as early as possible. Tick items as they land.
Each phase ends with a short demo you could show someone.

## Phase 1 — Infrastructure skeleton ✅ (2026-11-16)
- [x] `docker-compose.yml` with MongooseIM 6.2.1, PostgreSQL 16, MongoDB 7 (healthchecks, named volumes)
- [x] MongooseIM config: domain `chaterl.localhost`, `mod_muc`, `mod_websockets`, PostgreSQL auth/MAM
- [x] Load MongooseIM PostgreSQL schema on first start
- [x] MongoDB collections + indexes (`infra/mongo/init-indexes.js`)
- [x] Test users + one MUC room (`infra/mongooseim/dev-seed.sh`); two tabs chatting via `tools/xmpp-smoke`
- **Demo:** two tabs chatting through your own XMPP server

Learned in Phase 1 (carry into Phase 2):
- Stream management keeps a dropped session resumable (default 10 min), so a reload without a clean
  disconnect leaves the old nickname in the room and rejoining fails with `<conflict/>`. The real client
  must close the stream on `pagehide` *and* handle `conflict` (retry with a suffixed nick, or resume the session).
- Messages from the room itself (no resource in `from`, e.g. the subject) must be handled separately.
- MUC join `<history/>` is held in memory by mod_muc and is lost when MongooseIM restarts; the durable
  copy is the MAM archive in PostgreSQL. The real client should load room history via MAM (XEP-0313).

## Phase 2 — Web client foundation
- [x] Vite + React + TS + Tailwind scaffold, ESLint, Vitest (slice 2a)
- [x] `xmpp/` module: connect, reconnect with backoff, join/leave MUC, send/receive groupchat
      (2a done: connect, join/leave, send/receive, nick-conflict retry, connection-lost; 2b-1 done: reconnect with
      backoff, keepalive, liveness probe; 2b-2a done: room history from MAM; 2b-2b done: "Load earlier messages")
- [x] Chat page: MessageList, Composer, OccupantList (slice 2a)
- [x] Branding & UI polish: product name "Nearby", design tokens, dark mode, chat bubbles, plain-language UI (slice 2a+, ADR-009)
- [x] `geo/useLocation` with permission/error states; dev-mode map location picker
      (2c-1 done: location states, own geohash encoder, keyboard dev picker, temporary client-side area room, ADR-013;
      2c-2 done: dev-only Leaflet map picker, ADR-014, verified live 2026-11-19)
- [x] **Demo:** client-side geohash → join room → chat (temporary, before geo_service). Verified live 2026-11-19 (ADR-013).

Carry-forward for the next slices (from the 2a/2a+ reviews):
- **2b (RESOLVED in 2b-1, except the AC14 diagnosis pending a real background drop):** sessions drop while the tab is in the background ("Connection lost"). Every observed drop happened while the
  page was backgrounded or hidden, which points to the browser freezing it rather than a server idle timeout. First log
  the WebSocket close code and reason in `web/src/xmpp/`, then design keepalive and reconnect (XEP-0199 ping or
  `mod_websockets` `ping_rate`; possibly XEP-0198 resumption, which the server already enables). Check option names
  against the MongooseIM 6.2.1 docs.
- **2b (RESOLVED in 2b-1; Probe A: history copies on rejoin carry the same stanza-id, so `historyMaxStanzas` is kept):** clear the room timeline on sign-out/disconnect, but keep it across nick-conflict retries (regression test
  first). This fixes the stale "bob joined" notice after signing in again.
- **2b-2:** MongooseIM adds `<stanza-id by=room>` to MUC messages, so de-duplicate MAM history against live messages by stanza-id.
- **2b-2 BLOCKER (RESOLVED in 2b-2a, ADR-011):** the MongooseIM 6.2.1 room archive was broken in our setup.
  - Root cause: with no MUC rate limit configured, `mod_muc_room` does not keep the sender's activity record, so MAM gets timestamp 0.
  - Workaround: a generous `user_message_shaper` on `mod_muc`, plus `async_writer.enabled = false` for the MUC archive. Re-check on any MongooseIM upgrade.
  - Original symptoms (Probe B, 2026-11-17):
  - MUC MAM ids are tiny and counter-like (257, 513, … = microseconds 1, 2, … << 8), so result `<delay>` stamps read 1970-01-01.
  - A `start` = now−24h filter returns `count 0`.
  - After a restart, new messages collide with existing ids (`archive_muc_single_message_failed reason=duplicate_key`) and are silently dropped.
  - The container clock is correct.
  - Also confirmed: `urn:xmpp:mam:2` is supported; `result@id` uses the live stanza-id format; a bogus `<after>` gives `item-not-found`.
- **2c (RESOLVED in 2c-1):** once the dev room form is gone, make the chat card fill the remaining height (`flex-1 min-h-0`), so the
  desktop page stops scrolling vertically.

## Phase 3 — geo_service ✅ (2026-12-04)
- [x] rebar3 app, supervision tree, sys.config, Dockerfile (slice 3a, ADR-015)
- [x] `geohash` module with EUnit + PropEr tests (encode/decode round-trip, neighbours) (slice 3a)
- [x] Cowboy: `/api/health`, `/api/session`, `/api/locate` (3a `/api/health`; 3c `/api/session`; 3d `/api/locate`, ADR-018, verified live 2026-11-21)
- [x] MongoDB pool + `geo_store`; `init-indexes.js` (slice 3b, ADR-016: supervised driver topology, `/api/ready`, rooms upsert)
- [x] Slice 3b.1: reap leaked Mongo heartbeat connections on a hung server (ADR-016 quirk 10, verified live 2026-11-21)
- [x] MongooseIM admin API integration: register users (slice 3c, ADR-017, verified live 2026-11-21)
- [x] Lock down MUC: `default_room.public = false` (a public disco listing of geohash rooms would reveal
      which cells are active, a location leak) and restrict room creation to geo_service/admin
      (slice 3f-1, ADR-020, verified live 2026-11-23: members-only rooms, membership granted by `/api/locate`)
- [x] Slice 3f-2: revoke the old room's membership on move (supervised ETS owner of user → last room; set the old
      room to NONE after the new grant), and decide what to do with memberships already in `muc_room_aff`
      (ADR-021, verified live 2026-11-25; none existed in dev, manual cleanup SQL in ADR-021)
- [x] Slice 3f-3: membership reconciliation on start, on load and after a `geo_membership` restart (MongooseIM `listRooms` ×
      `listRoomAffiliations`, present members adopted, absent revoked; ADR-022, verified live 2026-12-02)
- [x] Slice 3g: opaque room names (`r_` + base32 HMAC-SHA256 of the cell under `ROOM_NAME_SECRET`; Mongo rooms hold
      the opaque id only) closing the ADR-020 deterministic-name residuals (ADR-023, verified live 2026-12-04)
- [x] Slice 3e-1: `POST /api/session/renew` (server, ADR-019, verified live 2026-11-21)
- [x] Slice 3e-2: client identity (Welcome, device credential, token manager; verified live 2026-11-21)
- [x] Client switches to `/api/locate` for room assignment (3e-3: only the cell centre is sent, server-assigned rooms, ADR-019, verified live 2026-11-22)
- **Demo:** rooms assigned by the server, recorded in MongoDB under opaque names. Verified live 2026-11-22 (ADR-019
  "Live evidence (3e-3)") and 2026-12-04 (ADR-023 "Live evidence (3g)"). **Phase 3 closed 2026-12-04.**

Carry-forward from 3e-3:
- Hidden-tab reconnects leave stream-management nick ghosts (`name-2`) until the old session times out. Resume the
  XEP-0198 stream on reconnect, or shorten the resumption timeout (reconnect area, ADR-010).
- Non-blocking review suggestions: make the unreachable `aborted` branch in `geo/roomAssigner.ts` a plain return; key Chat's
  "Share your location" empty text on `cell === null` (one-frame flicker); export `browserTimers` from `api/` like `browserOnline`.

Carry-forward from 3f-1 (ADR-020):
- Reconfigure-on-load before any future MUC room-config change (stored room options override `default_room`).
- Phase 4: MAM purge (sender JID per room for 24 h), idle room deletion, revisit temporary rooms.
- Phase 5: MUC nickname registration (`jabber:iq:register` to `muc.<domain>`) can block a nick in every room.
- Phase 6: MongooseIM `loglevel = "error"` (it logs JID + room on a denied creation); MongooseIM cold-boot race when the
  Docker daemon restarts containers (RDBMS pool start timeout); automatic lobby reload instead of re-running `dev-seed.sh`.
- Small cleanups: run the access-recovery trigger in a layout effect (one frame of "You can't open this room." before
  "Joining…"); validate `XMPP_ROOM_OWNER` in `entrypoint.sh`; map a rejected `locate()` to `unavailable` in `roomAssigner`;
  drop the always-false `created` on `room-joined`; the dead 201 branch in `tools/xmpp-smoke`; stream-management ghosts
  inflate occupant counts and hold nicknames.

Carry-forward from 3f-2 (ADR-021):
- ~~Phase 4: expire the last membership N hours after the last locate (tracker rows need timestamps; supervised worker) and
  bound the `geo_membership` ETS table~~ RESOLVED by 4c (ADR-027: `active_ms`, 30 min window, expiry tick in `geo_reconcile`,
  `membership_max_rows` cap); still open: idle `deleteRoom` must drop the room from every tracker entry (else load-to-revoke
  recreates it); align `geo_rate` with the tracker.
- Any account-deletion flow must revoke memberships before `removeUser` (MongooseIM 6.2.1 keeps MUC affiliations).
- MongooseIM `loglevel` must stay `warning` or stricter (at info it logs user JID + room on affiliation changes).
- Re-apply the admin httpc profile options when inets restarts its `httpc_manager`; add
  `geo_xmpp_admin:stop_http_profile/0` so the profile name lives in one place; a unit test with a raising `settle/2`.
- Investigate the intermittent `mc_server` noproc crash report seen once by `logs_contain_no_coordinates` (round 1 of 3f-2).

Carry-forward from 3f-3 (ADR-022):
- ~~Priority: idle WebSocket drops~~ RESOLVED 2026-12-02 (ADR-010 amendment): `mod_websockets` `timeout` defaulted to 60 s and
  closed every idle client before mod_ping's first ping (~92 s), so idle tabs reconnected every minute and left ghost nicknames.
  Set to 150 s; verified live (idle web tab 181 s with 0 reconnects and no idle-drop ghosts; dead clients still reaped at ~124 s).
- ~~Ghosts on abrupt closes remain~~ SHORTENED by 4c (ADR-027, U2-A): `mod_ping` is now 30/15 s, so an orphaned session is killed
  60 s after the client's last stanza (was 124 s). Original note: an abruptly closed socket (network blip, frozen/background tab, proxy timeout) leaves an
  orphaned c2s session holding the nickname until mod_ping kills it (~124 s after the client's last stanza; ADR-010 amendment).
  Options: a lower `ping_interval`/`ping_req_timeout` (keep `mod_websockets` `timeout` above `ping_interval + 2 × ping_req_timeout`),
  or a Phase 6 change. Idle drops are now ruled out as a cause of the background-tab drops (Phase 2 carry-forward).
- Phase 6 reverse proxy: its idle/read timeout must exceed 150 s (nginx's default `proxy_read_timeout` of 60 s would bring the
  idle drops back), or enable `ping_rate` below 60 s.
- `geo_reconcile`: ~~treat deadline exhaustion after a late lock grant as `busy`~~ and ~~tag timer messages with their ref~~
  RESOLVED by 4c (ADR-027 D8); still open: no double `rooms` count on re-list; don't reset `attempt` in `listed/2`
  while a room backoff is armed; define `sweep_now` mid-sweep semantics; tidy `geo_auth` duplicate comment.
- Scale: `listRooms` costs N+1 SQL on MongooseIM and drops rooms that don't answer within 100 ms; revisit before Phase 6.
- ~~Phase 4: feed membership expiry into the reconcile queue (ADR-022 D8)~~ RESOLVED by 4c (ADR-027 D3: one tagged queue);
  keep idle `deleteRoom` consistent with the tracker (4d-1).

Carry-forward from 3g (ADR-023):
- Spoofing: anyone with a token can claim any location via `/api/locate` and learn that cell's room name; 3g hides cells
  from XMPP observers only (never claim "cells are hidden from users"). Phase 4 `geo_rate` + impossible-jump check; Phase 6.
- Past-visitor monitoring: a former occupant knows the room name and can watch its occupant count / existence via room
  disco#info (answered to anyone). Revisit with Phase 4 room lifecycle (or epoch-rotating names, rejected for now, P1-B).
- IQ restore bypasses the reconciler (pre-existing): after a MongooseIM restart service disco#items lists stored room names
  and any user can load them by IQ; such rooms are never reconfigured/reconciled and stale memberships revive until the next
  sweep. ~~Phase 4: periodic sweep~~ BOUNDED by 4c (ADR-027 D6: the sweep repeats every 15 min, so a stale membership revived this way
  is revoked within one interval; not closed); Phase 6: restrict or rate-limit service disco.
- Key rotation renames every room (MAM of old names lost, orphans until the Phase 4 purge / idle deletion): rotate
  `ROOM_NAME_SECRET` only on a leak. Phase 4/5 recompute names from cells (neighbours via `_id $in`).
- MongooseIM logs the probe string at warning on a denied creation; covered by the Phase 6 `loglevel` item.
- Small items: compose `${JWT_SECRET:?…}` / `${ROOM_NAME_SECRET:?…}` guards so compose fails fast; compute
  `printed(events_since(Config))` once in `geo_locate_SUITE` `crash_in_room_access`.
- CLAUDE.md still mentions a `rooms.center` 2dsphere index (removed by ADR-023); the owner updates it.

Carry-forward from 4a (ADR-024):
- ~~Do not deploy publicly between 4a and 4b~~: closed by 4b (ADR-026).
- ~~No heartbeat locate: 4c's membership expiry must treat occupants as active or add a heartbeat.~~ RESOLVED by 4c (ADR-027 D4:
  occupants are never expired; the occupancy read is the guard, no heartbeat).
- Small item: guard `commitMove` against a non-`moved` state (needs `moved` computed before `commitMove` in `useArea`); today the
  button is only shown when `moved` is true.

Carry-forward from 4b (ADR-026):
- ~~Sign-up orphan accounts~~ RESOLVED by 4c-2 (ADR-027 addendum). Was: (pre-existing, seen live under CPU load) when `register_user` hits the 5 s admin timeout, geo_service
  answers 503 and its rollback `remove_user` can reach MongooseIM before the slow register commits. That leaves an XMPP account
  with no profile, and nothing is logged (`log_failure/2` skips `unavailable`/`not_found`, and `geo_session:register/4` logs
  nothing on that branch). Fix: a `session_rollback` event with `step => register` plus a reason atom; a delayed second
  remove or an orphan-account sweep (users vs profiles); optionally a longer register timeout. Also correct the header comment
  at `geo_session.erl:13`.
- Small items: `geo_room_access_tests` is meck-heavy (~2 min) and can time out on a loaded machine. 4c wrapped the `move_*` cases in `{timeout, 60, …}`, but
  `no_move_never_calls_geo_rate` still flakes inside meck's own 5 s `set_expect` call, which no eunit timeout fixes: create
  `meck:new(geo_rate)` once in `setup/0`; `ok = accept_move(...)` would read better than the bare call.

Carry-forward from 4c (ADR-027):
- ~~**4c-2 (user decision U3-A, right after 4c): sign-up orphan accounts.**~~ DONE (ADR-027 addendum: `session_rollback` log + `geo_account_cleanup` retries at +30 s / +120 s). (1) Log `session_rollback` with `step => register` and
  `reason => unavailable | bad_response | rejected`; (2) a delayed second `removeUser` at about +30 s and +120 s, owned by a supervised
  worker (could reuse 4c's unit queue as `{remove_account, Localpart}`; `not_found` means done); (3) correct the header comment at
  `geo_session.erl:11-13`; (4) optionally a longer register timeout. Rejected: a `listUsers` x `profiles` sweep (O(all users), races
  in-flight sign-ups).
- Occupancy race: a user who rejoins between the occupancy read and `set_none` sees "removed" and is recovered by the ADR-020 path.
- ~~An inert membership in a room that is never loaded again stays in Postgres until 4d-1~~ RESOLVED by 4d-1 (ADR-028): the janitor deletes the room with its affiliations.
- A permanently failing revoke is retried every tick (one `room_revoke_failed` per minute); more than 512 such rows could crowd out
  healthy candidates in a tick's window query. ~~4d-1 must drop such rooms from the tracker~~ RESOLVED by 4d-1 (ADR-028 D4: a revoke
  of a retired room is done without loading it).
- `listRooms` N+1 SQL every 15 min (periodic sweep), now bounded by 4d-1 to rooms active in the last 24 h.
- Re-arm of the periodic sweep, `expire_now`/`sweep_now` replies and `membership_expiry_done` wait for the queue to drain; `oldest/1`
  copies the table each tick while over the cap; pending retries load an unloaded room every tick (`revoke/3`).
- Restart order is irrelevant for correctness; restart MongooseIM first (and wait for healthy) only to reproduce the IQ-restore bypass.
- An idle open tab keeps its membership indefinitely, by design; geo_service sees no leave events (ADR-024 occupancy guard).
- Any future account deletion must revoke `current` and `pending` under the user's lock, `forget`, then `removeUser` (ADR-027 D9).
- The N1 flash ("You can't open this room." for one frame on the post-expiry recovery) is the known 3f-1 carry-forward.

## Phase 4 — Room lifecycle & movement
- Decisions (user, 2026-12-06): **P4-1-A** no per-cell geo_room processes (see item 1); **P4-2-A** slice order 4a → 4b (geo_rate +
  impossible-jump) → 4c (membership expiry) → 4d-1 (idle room retirement) → 4d-2 (MAM 24 h purge). 4a, 4b, 4c, 4c-2 and 4d-1 done; 4d-2 (MAM 24 h purge) done too: Phase 4's planned slices are complete. Plan:
  `.claude/plans/phase-4-breakdown.md`.
- [ ] `geo_room` process per active cell with idle shutdown under `geo_room_sup` — superseded by P4-1-A: no per-cell processes;
      single supervised workers + a room-keyed lock (ADR-025 with the first server slice that needs it)
- [x] Client hysteresis + automatic room switching + "you entered …" notice (slice 4a, ADR-024; live-verified 2026-12-06)
- [x] `geo_rate`: token bucket + impossible-jump rejection; `geo_rate` also limits POST /api/session and POST /api/session/renew per client IP (trusted-proxy XFF) (slice 4b, ADR-025/026; live-verified 2026-12-06)
- [x] Membership lifecycle: expiry 30 min after the user leaves the room (occupants never expired), periodic 15-min reconcile sweep, membership table cap, ghost reaping in 60 s via mod_ping 30/15 (slice 4c, ADR-027; live-verified 2026-12-07)
- [x] Sign-up orphan accounts: log the register rollback and retry the cleanup (slice 4c-2, ADR-027 addendum; 2026-12-09)
- [x] Idle room retirement: rooms nobody located into for 24 h and nobody is in are deleted with their history (slice 4d-1, ADR-028; 2026-12-09)
- [x] Ephemeral history: MAM limited to last 24 h for active rooms (slice 4d-2, ADR-029; switched on 2026-12-10)
- **Demo:** walk (or drag the dev pin) across cells and watch rooms switch

## Phase 5 — Differentiators
- [x] Range picker (Block / Neighborhood / Area; ADR-030)
- [x] Named places: seed script + `/api/places` + place-labelled rooms (ADR-031)
- [x] Rich presence statuses (ADR-032)
- [x] Moderation: block, report, mute room, per-room slow mode (ADR-033)
- **Demo:** the full product story

## Phase 6 — Polish & ship
- [ ] Deploy (single VPS + Docker Compose + Caddy for TLS) — stack ready (`docker-compose.prod.yml`, `docs/DEPLOY.md`, ADR-035); needs a server and a domain
- [ ] README with architecture diagram, screenshots, demo GIF, live link
- [ ] CI (GitHub Actions): rebar3 eunit/ct/dialyzer, npm lint/typecheck/test — workflow written (`.github/workflows/ci.yml`, ADR-034); tick after the first green run on GitHub
- [x] Production hardening: random Erlang distribution cookie, TLS-only XMPP behind
      the reverse proxy, real certificates instead of the image's fake ones (ADR-035)
- [ ] Greeter bot for cold start
- [x] MongooseIM `auth.max_users_per_domain` backstop before going public (the per-IP session rate limit landed in 4b, ADR-026; ADR-035)
- **Demo:** public URL on your resume

## Stretch
- [ ] Map heat-view of activity
- [ ] Pinned messages / polls
- [ ] Neighbour-cell reading mode
- [ ] Federation between two MongooseIM nodes

Carry-forward from 4d-1 (ADR-028):
- Grant/delete race (milliseconds before `deleteRoom`) kicks the occupant without 110/321: the client shows "removed"; consider a
  client copy for a destroyed room if it is ever seen live.
- MUC rooms without a Mongo document (TTL while the janitor was down 6+ days, key rotation) are not found by the janitor.
- No room-keyed lock (ADR-028 D5 deviates from ADR-025); revisit only if the race is seen in practice.
