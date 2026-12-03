# Plan: Slice 3g — opaque room names

Status: PLANNED by supervisor 2026-12-03 (HEAD b5870ba). New **ADR-023**; amends ADR-018/019/020/021/022, ARCHITECTURE, README, `.env.example`, `init-indexes.js`. CLAUDE.md user-owned (proposals at the end).

**User decisions (2026-12-03):** N1-A (new `ROOM_NAME_SECRET`, must differ from `JWT_SECRET`), M1-A (Mongo rooms hold the opaque id only, no geohash/centre), G1-A (delete the 8 orphaned `g?_` MAM messages and 7 archives — approved, run by the orchestrator), P1-A (document the two residuals for Phase 4/6). R1-A (single key, rotation documented as disruptive but safe) taken as recommended.

**Breaking dev change:** geo_service refuses to start until the user adds `ROOM_NAME_SECRET` to their own `.env` (`openssl rand -hex 32`). No agent reads `.env`.

## Goal
Every cell room is named `r_` + 26 lowercase base32 chars of HMAC-SHA256(`ROOM_NAME_SECRET`, cell) instead of `g7_<geohash>`, so an observer of an XMPP room name (disco after a MongooseIM restart, room disco#info, existence probes) can't tell its cell. Nothing in geo_service parses a room name back into a cell, and no stored record links a room name to a cell.

## Context
- Phase 3 last slice; depends on 3f-1/2/3. ADRs: 020 D4-A + residuals (closed here), 019 D3 + "Client implementation (3e-3)" (exact-equality check, error table), 021 D5 / 022 D5 (cell guard `geo_cell:parse_room_id/1`), 018 (rooms doc "six keys"), 016 (rooms collection).
- Touched: `geo_service/src/{geo_cell,geo_locate,geo_http_locate,geo_http,geo_store,geo_room_access,geo_reconcile,geo_config,geo_service_app,geo_log_redact}.erl`, `config/{sys.config.src,shell.config}`; new `src/geo_room_name.erl`. Tests: `geo_cell_tests`, `geo_locate_tests`, `geo_config_tests`, `geo_room_access_tests`, `geo_reconcile_tests`, `geo_log_redact_tests`, `geo_fake_mim`, `geo_locate_SUITE`, `geo_mongo_SUITE`, `geo_http_SUITE`, `geo_session_SUITE`; new `geo_room_name_tests`. Web: `web/src/api/locate.ts`; tests `tests/api/locate.test.ts`, `tests/geo/roomAssigner.test.ts`, `tests/xmpp/jid.test.ts`, `tests/fixtures/stanzas.ts` + any `g7_` fixture. Infra: `docker-compose.yml`, `.env.example`, `infra/mongo/init-indexes.js`.
- Not touched: `infra/mongooseim/*`. No new dependency (`crypto` already used by `geo_auth`; PropEr already a test dep).

## Verified facts (MongooseIM 6.2.1 source in the container; psql/mongosh counts)
1. `mod_muc` `max_room_id` defaults to `infinity` (`mod_muc.erl:221`, `:265`), unset in our template; checked only in `check_user_can_create_room/5` (`:856-859`). `max_room_name`/`max_room_desc` limit title/description, not the id (`mod_muc_room.erl:3276`, `:3283`).
2. Localparts go through `stringprep:nodeprep` (**case-folds to lowercase**), < 1024 bytes (`jid.erl:38`, `:185`). Postgres `muc_rooms.room_name VARCHAR(250)` (`priv/pg.sql:276`), `mam_server_user.user_name varchar(250)` (`:219`). A 28-byte lowercase `[a-z2-7_]` name fits; base64/uppercase would be corrupted by case folding.
3. Service disco#items (`iq_disco_items/4`, `mod_muc.erl:944-947`) merges online rooms with `get_persistent_vh_rooms` (`:1168`); loaded rooms filtered via `room_to_item/4` (`:956`); **stored unloaded rooms are listed to anyone by name** (`:967-971`) — still true for opaque names, but they carry no cell.
4. Room disco#info (`mod_muc_room.erl:3790-3798`, `:3823-3828`) has no affiliation check; returns identity name `get_title/1` (`:3855`; the localpart when the title is empty) and `muc#roominfo_occupants`. Still answered for opaque rooms.
5. Packets to an unloaded room (`route_to_room/4` :647; `get_registered_room_or_route_error/4` :667): a typeless presence → `check_user_can_create_room` (:677) → non-owner `not-allowed` whether stored or not. **Any other packet (IQ, message) calls `restore_room` with no ACL check** (:719-750): missing → `item-not-found`; stored → **restored (loaded)** by the sender. So disco#info on a guessed `g7_` name → `item-not-found`; a joiner gets `not-allowed` for any unloaded name.
6. `check_user_can_create_room_failed` logged at warning with `room_id` (:860+) — the attacker's probe string (ADR-020 D6, unchanged).
7. Admin GraphQL/CLI accept any lowercase localpart; ADR-020/022 call sequences don't depend on the format.
8. Web `xmpp/jid.ts` `ROOM_LOCALPART = /^[a-z0-9][a-z0-9_.-]{0,63}$/` accepts `r_` + 26 (`client.joinRoom` checks it, `client.ts:829`) — no change there.
9. Postgres (counts): `muc_rooms` 1 (`lobby`), `muc_room_aff` 3 — no `g7_` room/membership. `mam_server_user` 11 rows on muc hosts, 7 named `g?_*`, holding **8** `mam_muc_message` rows (orphaned test data); lobby 199.
10. Mongo `rooms` 0 docs; indexes `_id_`, `center_2dsphere`, `lastActiveAt_ttl` (604800 s).
11. Inventory of names/cells in geo_service: `geo_cell:room_id/1`, `parse_room_id/1`, `room_jid/2` used by `geo_http_locate:120` (grant RoomJid), `geo_locate:response/3` (`room_jid`), `geo_store:upsert/2` + `get_room/1` (`_id`), the two duplicated `is_cell_room/2` guards (`geo_room_access:186`, `geo_reconcile:562`). `geo_cell:centre_geojson/1` only in `geo_store`. `geo_membership` stores opaque JIDs, never parses. No log line carries a room/cell. Web: `api/locate.ts` `validate()` exact equality with `g${precision}_${cell}@${mucDomain}`; nothing else builds/parses names; labels use `room.cell`.

## Decisions (supervisor)
1. **Name**: `"r_" ++ base32lower(first 130 bits of HMAC-SHA256(Key, "nearby-room/v1:" ++ [$0 + Precision] ++ ":" ++ Geohash))` = 28 bytes, format `^r_[a-z2-7]{26}$`. RFC 4648 base32 lowercase (`abcdefghijklmnopqrstuvwxyz234567`) survives nodeprep; 130 bits = 26×5, no padding, ≥ RFC 2104 truncation guidance. `v1` tag + precision = domain separation. Precision not encoded in the name. `r_` can't collide with lobby, owner (`[a-z][a-z0-9-]`), `u`+hex, or `g7_`.
2. **Math**: all cells ≈ 2^35; birthday bound ≈ 2^-61 (≈ 2^-91 at 1e6 rooms); blind guess 2^130; with the key every p7 cell can be enumerated offline → **the key is the whole secret**. Collisions not handled.
3. **Key** = new `ROOM_NAME_SECRET` (N1-A): same rules as `JWT_SECRET` (32..512 printable ASCII without `"`/`\`, ≥ 10 distinct chars, not `change-me*`) and **must differ from `JWT_SECRET`**, else `{bad_config, room_name_secret}`. Raw bytes as HMAC key; added to `geo_log_redact` static secrets; passed only to the locate handler's cfg (session handlers get `SessionCfg` without it); geo_service container only, never mongooseim, never `VITE_*`.
4. **`geo_room_name` (new, pure) owns names.** `geo_cell` loses `room_id/1`, `parse_room_id/1`, `room_jid/2`, and (M1-A) `centre_geojson/1`. Guards become format checks `geo_room_name:is_room_jid(RoomJid, MucDomain)` (domain equality + `^r_[a-z2-7]{26}$`) replacing both `is_cell_room/2` copies. Recompute-and-compare is impossible (no cell in reconciler/revoke). Format check suffices because only the owner can create rooms (ADR-020 D1). `g7_`, lobby, foreign rooms fail the guard and are never touched.
5. **`/api/locate`**: same shape/key order `{cell, precision, range, room_jid}`; only `room_jid` format changes. `cell` stays (label + "answer is for my cell" check; leaks nothing). Handler computes `RoomId = geo_room_name:room_id(Key, Cell)` once inside the guarded section for store, grant and reply; `geo_locate:response/3` takes `RoomJid`.
6. **Mongo `rooms` (M1-A)**: `{_id: <r_ name>, precision, createdAt, lastActiveAt}` — 4 keys, no `geohash`, no `center`. `geo_store:touch_room/2,3` and `get_room/1` take opaque id + precision. Drop `center_2dsphere` from `init-indexes.js` and the live DB (step 10). Phase 4/5 recompute names from cells (neighbours → `_id $in`; per-precision names; places keyed later; TTL unchanged). Only a "which cells are active" enumeration is given up — the protected property.
7. **Client (amends ADR-019 D3/3e-3)**: a 200 is accepted only if `cell` matches `^[0-9b-hjkmnp-z]{5,7}$`; `precision` ∈ {5,6,7} = `cell.length`; `range` matches; `room_jid` splits at the first `@` into local `^r_[a-z2-7]{26}$` and domain **equal** to `mucDomain` (no resource, no foreign/look-alike domain). Assigner still requires `block`, 7 and the requested geohash. The client can't check the name belongs to that cell — accepted (server is the authority; a wrong room refuses the join). Error table unchanged; only the bad-response definition changes.
8. **Logs**: no room name ever logged; `geo_log_redact` backstop pattern `\br_[a-z2-7]{26}\b` → `[REDACTED]`.
9. **Old names**: ignored by the guards; tracker starts empty; no migration code.
10. **Lobby keeps its name**; `dev-seed.sh` unchanged.

## Decisions for the user (recommended first)
- **N1 Key source** — A: new `ROOM_NAME_SECRET` (must differ from `JWT_SECRET`; key separation). B: derive from `JWT_SECRET` (a JWT rotation silently renames every room).
- **M1 Mongo rooms keep geohash/centre?** — A: no, opaque id only (costs `center_2dsphere` and an active-cells enumeration; Phase 4/5 recompute). B: keep them (app DB maps name→cell; with MAM a 24 h user→cell history at rest).
- **R1 Key rotation** — A: one key, no versioning; rotation documented as disruptive but safe, only if the key leaks (renames rooms, loses ≤ 24 h MAM, orphans old rooms until Phase 4). B: versioned keys with dual lookup. C: forbid.
- **G1 Orphaned MAM of old `g?_` rooms** (8 messages, 7 archives) — A: delete once (orchestrator; mongooseim stopped; one transaction: `DELETE FROM mam_muc_message WHERE room_id IN (SELECT id FROM mam_server_user WHERE server = 'muc.<domain>' AND user_name ~ '^g[5-7]_');` then `DELETE FROM mam_server_user WHERE server = 'muc.<domain>' AND user_name ~ '^g[5-7]_';`; counts in ADR-023). B: leave for the Phase 4 MAM purge.
- **P1 Remaining linkage** — A: accept + document two residuals for Phase 4/6: (1) anyone can claim any location via `/api/locate` (spoofing; Phase 4 `geo_rate`); (2) a past visitor knows a room's name and can watch its occupant count via disco#info. B: daily epoch-rotating names now.

## Steps (N1-A, M1-A, R1-A, G1-A, P1-A)
1. **`geo_room_name.erl`** (new, pure, no logging): `room_id/2`, `room_jid/3`, `is_room_id/1`, `is_room_jid/2` (Interfaces); `crypto:mac(hmac, sha256, Key, Data)`, `<<Bits:130/bitstring, _/bitstring>>`, one char per 5 bits. Module comment: format, ADR-023, "the key is the whole secret", "never log a name together with a cell or subject".
2. **`geo_cell.erl`**: remove `room_id/1`, `parse_room_id/1`, `room_jid/2`, `centre_geojson/1` (+ exports, `geojson_point()` type if unused); header comment.
3. **`geo_config.erl`**: `parse_room_name_secret/1` reusing the `parse_jwt_secret/1` rules (no copy); `session/0` validates `room_name_secret` after `xmpp_room_owner`, rejects equality with the JWT secret (`{bad_config, room_name_secret}`), adds `room_name_key` to `session_cfg()`; add to `session_key()`.
4. **`geo_service_app.erl`**: `secrets/2` adds the room-name key.
5. **`geo_http.erl`**: `LocateCfg` gains `room_name_key`; session/renew handlers get `maps:remove(room_name_key, SessionCfg)`.
6. **`geo_http_locate.erl`**: `cfg()` gains `room_name_key := binary()`; inside the guarded section `RoomId = geo_room_name:room_id(Key, Cell)` → `geo_store:touch_room(RoomId, Precision)` → `RoomJid` → `assign/3` → `geo_locate:response(Cell, Range, RoomJid)`. Statuses/order unchanged.
7. **`geo_locate.erl`**: `response/3` takes `RoomJid`.
8. **`geo_store.erl`**: `touch_room(RoomId, Precision)` / `(RoomId, Precision, Now)`; `$setOnInsert` only `precision`, `createdAt`; `get_room(RoomId)`; `room()` = `#{id, precision, created_at, last_active_at}`; `decode/1` requires `geo_room_name:is_room_id(Id)` and precision 5..7; comment "rooms hold no location; ids are opaque (ADR-023)".
9. **`geo_room_access.erl`, `geo_reconcile.erl`**: delete both `is_cell_room/2`, call `geo_room_name:is_room_jid/2`; guard log stays `step => guard, reason => not_a_cell_room`; comments; otherwise byte-identical.
10. **`infra/mongo/init-indexes.js`**: rooms comment `_id = "r_" + 26 base32 chars (opaque, ADR-023); no location fields`; remove the `center_2dsphere` createIndex; comment that the live DB needs `db.rooms.dropIndex("center_2dsphere")` once (orchestrator, live phase).
11. **`geo_log_redact.erl`**: pattern `{"\\br_[a-z2-7]{26}\\b", ?MASK}`; comment.
12. **Config**: `sys.config.src` `{room_name_secret, "${ROOM_NAME_SECRET}"}`; `shell.config` dev-only value differing from its JWT value; `docker-compose.yml` geo_service `ROOM_NAME_SECRET: ${ROOM_NAME_SECRET}`; `.env.example` `ROOM_NAME_SECRET=change-me-to-another-long-random-string` with comments (what it is; same rules as JWT_SECRET; must differ; `openssl rand -hex 32`; never logged; **changing it renames every room and drops their history, see ADR-023**).
13. **Test support**: `geo_fake_mim.erl` and all CT suites move to `r_` names; a helper (`geo_ct_http.erl` or new `test/geo_test_rooms.erl`) computes them with the suite key; suites setting `jwt_secret` also set a different `room_name_secret`; no test outside negative guard cases contains `g7_`.
14. **Web `src/api/locate.ts`**: `const ROOM_LOCAL_RE = /^r_[a-z2-7]{26}$/`; `validate()` replaces the equality line: `roomJid` string; `at = roomJid.indexOf('@')`; `at === 28`; `ROOM_LOCAL_RE.test(roomJid.slice(0, at))`; `roomJid.slice(at + 1) === mucDomain`. Header comment (ADR-023). No other source change.
15. **Docs** (coder): **ADR-023** (Context; Decisions (user); Decisions 1–10; Verified facts 1–11 with sources; Residuals; Consequences; empty `### Live evidence (3g)`). Status lines: ADR-020 (D4-A resolved; residuals → ADR-023), ADR-019 3e-3 ("Validation by equality" → ADR-023 D7), ADR-021 D5 / ADR-022 D5 (guard wording), ADR-018 ("six keys" → "four keys, ADR-023"). ARCHITECTURE: room-name lines (~76, ~90–93), data model (~235–241), module table (`geo_cell`, new `geo_room_name`, `geo_store` takes room ids), `/api/locate` row, "Status (Phase 3g)". README (~77, ~147): `r_…` example; mongosh finds by `precision` or lists all. ROADMAP left to the orchestrator.

## Interfaces
```erlang
%% geo_room_name (new)
-define(PREFIX, <<"r_">>).
-define(TAG, <<"nearby-room/v1:">>).
-define(BITS, 130).                       %% 26 base32 chars
-spec room_id(Key :: binary(), geo_cell:cell()) -> <<_:224>>.          %% 28 bytes
%%   Data = <<?TAG/binary, ($0 + Precision), ":", Geohash/binary>>
-spec room_jid(Key :: binary(), geo_cell:cell(), MucDomain :: binary()) -> binary().
-spec is_room_id(term()) -> boolean().    %% exactly <<"r_", 26 bytes in [a-z2-7]>>; total on any term
-spec is_room_jid(term(), MucDomain :: binary()) -> boolean().  %% split at first "@": [Local, MucDomain], is_room_id(Local); no resource
%% geo_config
-spec parse_room_name_secret(term()) -> {ok, binary()} | error.
%% session_cfg() gains room_name_key := binary(); session_key() gains room_name_secret
%% geo_store
-spec touch_room(RoomId :: binary(), geo_cell:precision()) -> {ok, created | updated} | {error, mongo_unavailable | write_failed}.
-spec touch_room(RoomId :: binary(), geo_cell:precision(), erlang:timestamp()) -> same.
-spec get_room(RoomId :: binary()) -> {ok, room()} | not_found | {error, mongo_unavailable | bad_document}.
-type room() :: #{id := binary(), precision := geo_cell:precision(), created_at := erlang:timestamp(), last_active_at := erlang:timestamp()}.
%% geo_locate
-spec response(geo_cell:cell(), geo_cell:range(), RoomJid :: binary()) -> [{binary(), binary() | integer()}].
%% geo_http_locate cfg() gains room_name_key := binary()
```
Mongo: `{ _id: "r_<26>", precision: 7, createdAt: Date, lastActiveAt: Date }`. HTTP 200: `{"cell":"u4pruyd","precision":7,"range":"block","room_jid":"r_<26>@muc.<domain>"}`; others unchanged. TS: `LocateAnswer` unchanged; `ROOM_LOCAL_RE` module-private.

**Test vectors** (Node `crypto` + Python `hmac`/`base64.b32encode`), Key = `test-room-name-key-0123456789abcdef`:
- p7 `u4pruyd` → `r_nbb4vyrjjtcyurctiqll4i5p6l`
- p7 `u4pruye` → `r_jamvwvbtr7auaq5khghvmatyiy`
- p6 `u4pruy` → `r_onaamr6ecnpwtuts625b2ua4c7`
- p5 `u4pru` → `r_45xdkaaa6qptueekayrrugkwqy`
- Key `other-room-name-key-0123456789abcdef`, p7 `u4pruyd` → `r_4zmsruc67x233rzexdoouhkktv`

## Tests required
- `geo_room_name_tests.erl` (EUnit + PropEr): the five vectors exactly; PropEr over valid cells: `prop_format`, `prop_stable`, `prop_distinct_cells`, `prop_distinct_precision` (p7 and its p6/p5 prefixes → three names), `prop_key_sensitive`. `is_room_id` rejects `g7_u4pruyd`, `lobby`, `r_`+25/27, uppercase, `0/1/8/9`, `-`, `r-…`, non-binaries, `<<"r_", 26 valid, 0>>`. `is_room_jid` rejects foreign domain, look-alike (`mucXchaterl.localhost`), resource, missing `@`, two `@`.
- `geo_cell_tests`: drop room-id tests; assert removed functions not exported (`code:ensure_loaded` + `erlang:function_exported`).
- `geo_config_tests`: `parse_room_name_secret` accept/reject mirroring JWT; `session/0` missing → `{bad_config, room_name_secret}`; equal to `jwt_secret` → same; valid → `room_name_key` in cfg; errors name the key only.
- `geo_locate_tests`: `response/3` echoes `RoomJid` in key order.
- `geo_room_access_tests`, `geo_reconcile_tests`: `r_` rooms through the same paths; `g7_u4pruyd@muc…`, `lobby@muc…`, `r_<valid>@muc.evil` → 0 admin calls (revoke logs `room_revoke_failed step=guard reason=not_a_cell_room`; reconciler no `listRoomAffiliations`).
- `geo_log_redact_tests`: an `r_` name in a report/string/nested term is masked; `user_abc…` and `r_`+25 untouched.
- `geo_mongo_SUITE`: `touch_room(RoomId, 7)` creates exactly `_id, precision, createdAt, lastActiveAt`; no `geohash`/`center` in `rooms`; created/updated as before incl. concurrent first-touch retry; `get_room` round-trip; bad `_id` → `bad_document`.
- `geo_locate_SUITE`: same centre → same `room_jid` matching `^r_[a-z2-7]{26}@muc\.`; different cells → different; equals `geo_room_name:room_jid/3` and the `u4pruyd` vector; fake MIM receives the opaque JID in `createInstantRoom`/`setUserAffiliation`; move revokes the old opaque room; reconcile group passes with `r_` rooms; log scan 0 hits for `r_[a-z2-7]{26}`, test geohashes, `g7_`, `muc.`, test subs outside `session_created`.
- `geo_http_SUITE`, `geo_session_SUITE`: env only.
- Web `tests/api/locate.test.ts`: accepted valid `r_` for block/neighbourhood/area; rejected (bad-response): `g7_u4pruyd@MUC`, `r_`+25/27, uppercase, `0/1/8/9`, foreign domain, look-alike domain, resource, missing `@`, non-string, empty local; cell/precision/range rejections stay; remove "g6_ prefix for precision 7" and "different cell" cases; add "any valid opaque name is accepted for any cell".
- `tests/geo/roomAssigner.test.ts`: fixtures to `r_`; a valid opaque JID for another geohash is still bad-response.
- `tests/xmpp/jid.test.ts`: `isValidRoomJid('r_nbb4vyrjjtcyurctiqll4i5p6l@MUC')` true.
- `tests/fixtures/stanzas.ts` and other `g7_` fixtures → `r_` (no behaviour change).

## Acceptance criteria
- AC1 eunit, ct, dialyzer (0), fmt --check; npm typecheck, lint, test.
- AC2 `geo_room_name` sole producer; `grep -rn "parse_room_id\|room_id(\|\"g7_\|<<\"g\"" geo_service/src` → nothing; `-spec` on new exports.
- AC3 vectors and properties hold; format exactly `^r_[a-z2-7]{26}$`.
- AC4 geo_service refuses to start (`bad_config room_name_secret`) when missing/invalid/equal to `JWT_SECRET`; value never logged; key in redaction secrets, absent from session handlers' cfg.
- AC5 rooms doc exactly four keys, no location; `init-indexes.js` declares no `center` index.
- AC6 guards reject `g7_`, lobby, foreign rooms with 0 admin calls (unit + CT).
- AC7 web accepts only `r_…@<mucDomain>` + matching cell/precision/range; old format → bad-response; assigner still requires the requested geohash.
- AC8 [LIVE] setup: user added `ROOM_NAME_SECRET`; image rebuilt/recreated; 4 healthy; `db.rooms.dropIndex("center_2dsphere")` run, `getIndexes` = `_id_`, `lastActiveAt_ttl`; G1-A cleanup with counts (expected 8/7 → 0/0).
- AC9 [LIVE] two fresh identities at A: one 200 each, same `room_jid` matching `^r_[a-z2-7]{26}@muc\.chaterl\.localhost$`, join, "People here · 2", messages both ways, B reload → MAM history; `listRoomAffiliations <r_A>` owner + two members; `getRoomConfig` = constant (empty title).
- AC10 [LIVE] outsider (raw XMPP as alice, password read from `.env` by the script, never printed): (a) service disco#items while `r_A` loaded → 0 items; (b) disco#info `g7_u4pruyd@muc…` → `item-not-found`; (c) join `g7_u4pruyd` → `not-allowed`, `muc_rooms` count unchanged; (d) disco#info `r_A` → answered, identity name = `r_A`, nothing containing `u4pruyd`, occupant count recorded (P1); (e) join `r_A` → `registration-required`; (f) MAM `r_A` → `not-allowed`; (g) disco#info random valid-format `r_` → `item-not-found`.
- AC11 [LIVE] after `docker compose restart mongooseim`, before any re-locate: service disco#items lists `lobby` and `r_…` only, none containing A/B/C geohashes, no `g?_`; record whether disco#info on a listed name loaded it (`listRooms` as owner; fact 5 residual).
- AC12 [LIVE] revoke: A → B receives the 321 for `r_A` (within seconds); `r_A` owner only; `r_B` owner + user; user's `muc_room_aff` count 1.
- AC13 [LIVE] reconcile: X at B never joined; `restart geo_service` → within 30 s one `reconcile_done` with `rooms >= 1, revoked >= 1`; `r_B` owner only. Also the ADR-022 AC8 whole-stack variant with `r_` rooms.
- AC14 [LIVE] at rest: Mongo `rooms` `_id` all `r_`, `countDocuments({geohash:{$exists:true}}) == 0`, `countDocuments({center:{$exists:true}}) == 0`; Postgres `muc_rooms` = `lobby` + `r_` only; `SELECT count(*) FROM mam_server_user WHERE server LIKE 'muc.%' AND user_name ~ '^g[5-7]_'` = 0.
- AC15 [LIVE] logs: geo_service 0 hits for `r_[a-z2-7]{26}`, `u4pruy`, `g7_`, A/B/C cell-centre digits, `muc.chaterl`, `eyJ`, `xp1_`; test localparts only in `session_created`. MongooseIM: no `r_` name with a geohash; `check_user_can_create_room_failed` only for AC10 probe strings.
- AC16 [LIVE] production build: JS ≤ 278 934 B (baseline 274 934 B, delta reported); 0 hits for `g7_` and dev-only strings; 1 hit for `r_[a-z2-7]`.
- AC17 [LIVE] cleanup: test rooms loaded + deleted, accounts removed, profiles and room docs deleted; `muc_room_aff` = 3 lobby rows; `listUsers` = baseline.

## Risks / watch-outs
- **The key is the whole secret** (leak/dump → offline recompute of every cell's name, p7 ≈ 3.4e10 HMACs). Treat like `JWT_SECRET`; a test proves redaction.
- Rotation (R1-A) renames rooms, loses ≤ 24 h MAM, orphans old rooms until Phase 4 — `.env.example` and ADR-023 warnings mandatory.
- Spoofing (P1 residual 1): 3g hides cells from XMPP observers only; never claim "cells are hidden from users". Phase 4 `geo_rate` mitigates.
- Past-visitor monitoring (P1 residual 2): disco#info answers anyone.
- **IQ restore bypasses the reconciler** (fact 5, pre-existing): any user can load a stored room by sending an IQ; after a MongooseIM restart the names are listed, so an outsider can load every room; such rooms are never reconfigured/reconciled and stale memberships revive until the next sweep; resource abuse possible. Record in ADR-023 Residuals + ROADMAP (Phase 4 periodic sweep or reconcile-on-fast-path; Phase 6 service-disco restriction/rate limit).
- Timing: fast vs slow path shows the requester whether the room was loaded (they can join anyway); joins to a known name `registration-required` vs `not-allowed` (name-holders only); HMAC cost constant.
- CLAUDE.md MongoDB rule mentions `rooms.center` 2dsphere — user must update.
- The user's dev `.env` breaks until `ROOM_NAME_SECRET` is added; CT/shell carry their own values.
- Fixture sweep: change `g7_` mechanically, keep negative cases.
- `listRooms` N+1 / 100 ms unchanged; reword ROADMAP to "revisit before Phase 6".

## Out of scope
Epoch-rotating names (P1-B); key versioning (R1-B); restricting disco#info/service disco/IQ restore in MongooseIM; `geo_rate`/jump check; periodic sweep; idle room deletion/MAM purge (Phase 4); renaming the lobby; MongooseIM config changes; `/api/rooms/nearby` and places; changing `/api/locate` response keys; UI copy.

## Docs to update
ADR-023 (step 15; Residuals: P1 items, fact 5 IQ-restore bypass, occupant counts still answered but unlinkable for strangers, existence oracle for name-holders only, MongooseIM logs probe strings); status lines on ADR-018/019/020/021/022; ARCHITECTURE; README; `.env.example`; `init-indexes.js`. ROADMAP (orchestrator after live checks): tick 3g ("ADR-023, verified live <date>"); Phase 3 closed; carry-forwards (IQ-restore bypass, past-visitor monitoring, spoofing → `geo_rate`); reword the `listRooms` note.

## Proposed CLAUDE.md changes (user-owned; list only)
- Privacy: "Cell room names are opaque: `r_` + 26 base32 chars of HMAC-SHA256(`ROOM_NAME_SECRET`, cell) (ADR-023). Only `geo_room_name` computes them. Never build, log or store a room name together with its cell or geohash, and never put a cell in a room name, title, description or Mongo room document."
- Privacy: "geo_service never parses a room name. Guards are format checks (`geo_room_name:is_room_jid/2`)."
- MongoDB: "`places.location` uses a GeoJSON Point with a `2dsphere` index; `rooms` documents hold no location (opaque `_id`, ADR-023)." (replaces the `rooms.center` rule)
- Secrets: "`ROOM_NAME_SECRET` must differ from `JWT_SECRET`. Changing it renames every room and drops their history; read ADR-023 before rotating."
- Commands: first-time setup mentions generating both `JWT_SECRET` and `ROOM_NAME_SECRET` with `openssl rand -hex 32`.
