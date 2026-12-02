# Plan: Slice 3f-3 — membership reconciliation on start (and on load)

Status: PLANNED by supervisor 2026-12-01 (HEAD a217c20). New **ADR-022**; ADR-021 status line + restart residual → "see ADR-022". CLAUDE.md user-owned (proposals at the end).

**User decisions (2026-12-01):** U1-A (keep present members — adopt as current — and revoke absent ones at restart; overrides U2-A of 3f-2 for absent users at restart time), U2-A (reconcile each room when geo_service loads it), U3-A (a `geo_membership` owner restart also triggers a sweep).

## Goal
After a geo_service restart (or a `geo_membership` owner restart) no user stays `member` of a cell room geo_service doesn't know about, except users who are in that room right now — those are adopted as "current" there, so their next move revokes it through the normal 3f-2 path. Memberships in unloaded rooms are inert and are reconciled when geo_service loads the room. Startup and readiness never wait for this; it survives MongooseIM down at boot; it never touches the lobby, the owner, or a user locating at the same moment.

## Context
- Phase 3, slice 3f-3; depends on 3f-2 (ADR-021). ADRs 016 (supervision), 017 (admin client: constant documents, bodies never logged), 020 (restart trap, owner, load sequence), 021 (tracker, lock, `revoke/3`, `format_status/1`, U2-A).
- **Deviation from the ROADMAP wording** ("Mongo `rooms` × `listRoomAffiliations`"): the design does not use Mongo (Decision 1); the orchestrator rewords the ROADMAP line.
- Touched: `geo_service/src/{geo_xmpp_admin,geo_membership,geo_room_access,geo_service_sup,geo_service_app,geo_config,geo_auth}.erl`, `geo_service.app.src`, new `src/geo_reconcile.erl`; tests `geo_fake_mim.erl`, `geo_locate_SUITE.erl`, `geo_xmpp_admin_tests.erl`, `geo_membership_tests.erl`, `geo_room_access_tests.erl`, `geo_config_tests.erl`, new `geo_reconcile_tests.erl`; `geo_http_SUITE`, `geo_mongo_SUITE`, `geo_session_SUITE` only set one env key.
- No web changes, no new dependencies, no MongooseIM config change, no `.env` change.

## Verified facts (MongooseIM 6.2.1; release source in the container, read-only CLI + psql)
1. Admin schema (`priv/graphql/schemas/admin/muc.gql`; types in `global/muc.gql`): `listRooms(mucDomain: DomainName!, from: JID!, limit: PosInt, index: NonNegInt): MUCRoomsPayload{rooms: [MUCRoomDesc!], count, index, first, last}`, `MUCRoomDesc{jid!, title!, private, usersNumber}`; `listRoomUsers(room: BareJID!): [MUCRoomUser!]`, `MUCRoomUser{jid (nullable), nick!, role!}`; `listRoomAffiliations(room: BareJID!, affiliation: MUCAffiliation): [MUCRoomAffiliation!]`, `MUCRoomAffiliation{jid!, affiliation!}`. CLI `muc listRooms --help`: from, index, limit, mucDomain.
2. **`listRooms` returns loaded rooms only**: `mod_muc_api:get_rooms/4` (:67-78) → `mod_muc:get_vh_rooms/2` (:978-1026) merges online rooms with every persistent room from `mod_muc_rdbms:get_rooms/2` (:158-167, N+1 SQL), `ukeysort`, paginate; `mod_muc_api:room_to_item/3` (:451-460) keeps an entry only if it is a pid answering `get_disco_item` within **100 ms** — unloaded entries are silently dropped. RSM `count/first/last` are computed before that filter (live: `rooms: [], count: 1, first: "lobby"`). Never rely on count/first/last.
3. A loaded room is listed to `from` only if public or `from` is occupant/admin/owner (`mod_muc_room.erl:3866` `get_roomdesc_reply`, :1198). Our rooms are `public=false`, owned by the room-owner account → `from` = owner bare JID (live: accepted). That a loaded `g7_` room is listed is from source only → [LIVE] AC9.
4. `listRoomAffiliations` loaded rooms only (`get_room_affiliations/2` :305-314 → `room_users_aff/1` :555-561, no restore; live `room_not_found` on the unloaded lobby). The type filter compares the normalised value (`format_affs` :563-567) → fetch **unfiltered**, keep `MEMBER` ourselves.
5. `listRoomUsers` returns full occupant JIDs (`get_room_users/1` :241-247, `to_user_map(U, true)`); loaded only; select only `jid`.
6. ADR-021 facts hold: `setUserAffiliation` loaded only; NONE kicks matched occupants with 321; NONE deletes the `muc_room_aff` row; NONE for a non-occupant member sends no presence (inferred from the same code).
7. **Restart/revival hole**: rooms stay loaded until MongooseIM restarts (`hibernated_room_timeout` infinity) → after a geo_service-only restart every room loaded since MongooseIM started is visible to `listRooms`. After a MongooseIM restart all rooms are unloaded and memberships inert, but **they revive as soon as geo_service loads the room for anyone**.
8. Data now (counts only): `muc_rooms` 1 row (lobby), `muc_room_aff` 3 rows (owner + 2 members). Nothing to migrate.
9. geo_service: `geo_mongo` has no multi-document find; Mongo `rooms` covers 7 days, MUC rooms persist forever. `geo_membership:current/1` reads ETS in the caller; lock FIFO, max 4 waiters, holder monitored. `geo_room_access:revoke/3` has the cell guard and load-to-revoke. The pseudonymous-sub predicate exists twice (`geo_auth:valid_sub/1` private, `geo_http_locate:sub_check/3`). `gen_server:cast` to an unregistered name is a silent no-op.

## Decisions (supervisor)
1. **Source of truth: `listRooms` (from = owner)**, not Mongo `rooms`: covers every loaded room in one call regardless of TTL, no Mongo dependency. Unloaded rooms are inert → handled on load (U2-A). Rejected: Postgres; abusing RSM `first` with `limit=1`.
2. **Per-member rule under the member's lock (pure `decide/3`)**: tracked with `current = R` → keep; tracked elsewhere → revoke R (requeue as pending on failure); untracked + occupant of R → adopt R; untracked + not occupant → revoke (U1-A); untracked + occupancy unknown → skip (fail safe). Occupancy read **inside the lock, right before deciding**, one `listRoomUsers` per untracked candidate.
3. **`geo_reconcile`, supervised gen_server**, child after `geo_membership`, before `geo_http`, `permanent`, shutdown 5000. `init/1` only arms a timer (`reconcile_start_delay_ms`, default 5000). One FIFO deduped queue of room JIDs (max 4096; beyond → one `reconcile_queue_full` warning with a count). Producers: (a) sweep (`listRooms` → enqueue cell rooms); (b) `room_loaded/1` casts from `geo_room_access:load_room/3` (U2-A); (c) `request_sweep/0` cast from `geo_membership:init/1` (U3-A; no-op at first boot). Drained one room per `work` message, 20 ms pause between admin units → at most one admin call in flight. Each member unit has a **4000 ms deadline** (lock wait + calls), so a live locate (8 s) always gets the lock. Calls via the dedicated httpc profile, `min(5000, left)` timeouts, none below 250 ms.
4. **Failure / backoff**: `unavailable` from `listRooms` or inside a room → room back at the front, retry after `backoff_ms(N)` = 5000·2^(N-1), cap 300 000, reset on success. Other `listRooms` errors same backoff. Busy lock → counted, skipped. `room_not_found` meanwhile → dropped (inert). Everything idempotent.
5. **Guards**: only rooms with `geo_cell:parse_room_id/1` ok and domain = MUC domain (lobby/foreign → no `listRoomAffiliations` at all); only `MEMBER`; only `u`+32 lowercase hex `@<xmpp_domain>`; the owner never touched; revokes through `geo_room_access:revoke/3` (second guard layer).
6. **Process privacy** (as ADR-021 D6): atoms/counts only; public functions wrap calls in `try … catch exit:_`; callbacks guarded to bare `exit(reconcile_failed)`; `format_status/1` → counts (`queued`, `attempt`, `sweeping`), message/reason `redacted`, log `[]`; admin response bodies (occupant/member JIDs) never logged.
7. **Logging**: `reconcile_done` (notice) once per sweep when the queue drains: `rooms, members, kept, adopted, revoked, failed, busy, skipped` (integers); `reconcile_deferred` (warning) once per unavailability streak with `retry_in_ms`; `reconcile_failed` (warning) `step` ∈ `list_rooms | list_members | list_occupants | adopt`, `reason` atom; `reconcile_queue_full` with `dropped`; revoke failures keep `room_revoke_failed`, owner-down keeps `membership_tracking_failed`. On-load reconciles log nothing on success.
8. **Phase 4 boundary**: startup + on-load only, no periodic sweep. Phase 4 expiry can feed "expired (user, room)" units into the same queue (note in ADR-022).

## Decisions for the user (recommended first)
- **U1 Untracked memberships found at a restart** — A: revoke absent members, adopt present ones (overrides U2-A for absent users at restart time; on a fresh page load the client locates anyway; a reconnect-rejoin costs one invisible extra request via ADR-020 recovery). B: only record as pending revokes (does nothing for users who never return; more code). C: revoke every untracked member, present or not (every connected user sees "removed" at each restart/deploy). D: deferred revoke after a grace period (converges to A).
- **U2 Unloaded rooms** — A: reconcile on load (geo_service casts each room it loads; residual: a stale member could join in the ms–s window). B: load every room from Mongo `rooms` at startup (4+ calls per room, rooms stay loaded, misses >7 days). C: leave inert (stale membership revives when someone else locates there).
- **U3 `geo_membership` owner restart** — A: also triggers a sweep. B: geo_service restarts only.

## Steps (for U1-A, U2-A, U3-A)
1. **`geo_xmpp_admin.erl`**: constants `LIST_ROOMS_QUERY`, `LIST_MEMBERS_QUERY`, `LIST_OCCUPANTS_QUERY` (Interfaces); `list_rooms/4`, `list_members/3`, `list_occupants/3` + `*_request` + `parse_*`; `log_failure/2` status-only; header comment incl. "responses carry user JIDs; never logged".
2. **`geo_config.erl` + `geo_service.app.src`**: app env default `{reconcile_start_delay_ms, 5000}` (not in `sys.config.src`/`.env`); `geo_config:reconcile/0` validates integer 0..3 600 000 else `{bad_config, reconcile_start_delay_ms}`; `geo_service_app` reads it, passes `reconcile` into the sup args, logs the key only; add `geo_reconcile` to `registered`.
3. **`geo_membership.erl`**: `adopt/2` (insert `{U, R, []}` only if no row) with an `adopt` call clause, guarded; `init/1` ends with `geo_reconcile:request_sweep()` (fully qualified); module comment → ADR-022.
4. **`geo_reconcile.erl`** (new): Decisions 2–7. Export pure `decide/3`, `backoff_ms/1`. Pseudonymous-JID check: export `geo_auth:valid_sub/1` and use it (no third copy). Calls to `geo_xmpp_admin`, `geo_membership`, `geo_room_access` fully qualified. `geo_room_access:revoke/3` gets a ctx from the config with a per-unit deadline. A tracked user's failed revoke → `geo_membership:requeue/2`.
5. **`geo_room_access.erl`**: `load_room/3` calls `geo_reconcile:room_loaded(RoomJid)` after a successful create+configure (before `exit_owner`); never on the fast path or a failed load; comment.
6. **`geo_service_sup.erl`**: child spec between `geo_membership` and `geo_http`, comment; `args()` gains `reconcile`.
7. **`geo_fake_mim.erl`**: ops `list_rooms`/`list_affs`/`list_users` by field name — `listRooms` → loaded rooms `[{jid}]`; `listRoomAffiliations` → owner `nearby-rooms@<domain>` OWNER + `{aff, R, U}` MEMBER, or `room_not_found` when unloaded; `listRoomUsers` → `{occupant, R, FullJid}` or `room_not_found`. Helpers `put_aff/2`, `load_room/1`, `set_occupant/2`. `set_none` also removes that user's occupant rows (321 kick); `reset/0` also clears occupants. Modes `list_503`, `users_garbage` (`listRoomUsers` 200 non-JSON). Header.
8. **CT suites**: `geo_http_SUITE`, `geo_mongo_SUITE`, `geo_session_SUITE` and existing `geo_locate_SUITE` setup set `reconcile_start_delay_ms` to 3 600 000; reconcile cases set 100 where they restart the app.
9. **Docs**: ADR-022 (context, Decisions 1–8, U1–U3 as decided, verified facts + sources, residuals, Phase 4 hook, empty `### Live evidence (3f-3)`); ADR-021 status line + restart residual → "see ADR-022", amend U1-A text; ARCHITECTURE (tree, module table, "Locate & join": load triggers reconcile, "Status (Phase 3f-3)"). ROADMAP left to the orchestrator.

## Interfaces
```
query ListRooms($mucDomain: DomainName!, $from: JID!) { muc { listRooms(mucDomain: $mucDomain, from: $from) { rooms { jid } } } }
query ListAffiliations($room: BareJID!) { muc { listRoomAffiliations(room: $room) { jid affiliation } } }
query ListOccupants($room: BareJID!) { muc { listRoomUsers(room: $room) { jid } } }
```
Variables exactly `{"mucDomain", "from"}` (from = `<owner>@<xmpp_domain>`, bare) and `{"room"}`. No `limit`/`index`.
```erlang
%% geo_xmpp_admin
-spec list_rooms(admin(), MucDomain :: binary(), FromJid :: binary(), Timeout :: pos_integer()) ->
    {ok, [RoomJid :: binary()]} | {error, unavailable | unauthorized | bad_response}.
%%   200 data.muc.listRooms.rooms: list of #{jid := binary} -> jids; rooms null -> []; any malformed element -> bad_response.
-spec list_members(admin(), RoomJid :: binary(), Timeout :: pos_integer()) -> {ok, [UserJid :: binary()]} | {error, room_error()}.
%%   only affiliation =:= <<"MEMBER">>; deduped; element without binary jid/affiliation -> bad_response; room_not_found.
-spec list_occupants(admin(), RoomJid :: binary(), Timeout :: pos_integer()) -> {ok, [BareJid :: binary()]} | {error, room_error()}.
%%   resource stripped, deduped; any null/non-binary jid -> bad_response (fail safe).
-spec list_rooms_request(admin(), binary(), binary()) -> request().
-spec list_members_request(admin(), binary()) -> request().
-spec list_occupants_request(admin(), binary()) -> request().
-spec parse_list_rooms(non_neg_integer(), binary()) -> {ok, [binary()]} | {error, unavailable | unauthorized | bad_response}.
-spec parse_list_members(non_neg_integer(), binary()) -> {ok, [binary()]} | {error, room_error()}.
-spec parse_list_occupants(non_neg_integer(), binary()) -> {ok, [binary()]} | {error, room_error()}.
%% geo_membership
-spec adopt(UserJid :: binary(), Room :: binary()) -> ok | {error, exists | unavailable}.
%% geo_auth
-spec valid_sub(binary()) -> boolean().          %% now exported
%% geo_config
-spec reconcile() -> {ok, #{start_delay_ms := 0..3600000}} | {error, {bad_config, reconcile_start_delay_ms}}.
%% geo_reconcile
-type cfg() :: #{admin := geo_xmpp_admin:admin(), xmpp_domain := binary(), muc_domain := binary(),
                 room_owner := binary(), start_delay_ms := non_neg_integer()}.
-type counts() :: #{rooms | members | kept | adopted | revoked | failed | busy | skipped := non_neg_integer()}.
-spec start_link(cfg()) -> gen_server:start_ret().
-spec request_sweep() -> ok.                        %% cast
-spec room_loaded(RoomJid :: binary()) -> ok.       %% cast
-spec sweep_now() -> {ok, counts()} | {error, unavailable | busy}.
%%   sync (call timeout 120 s, exit -> busy): listRooms, enqueue, drain the whole queue, reply counts. Ops/test hook.
-spec decide(Tracked :: {ok, binary()} | none, Room :: binary(), Occupant :: boolean() | unknown) -> keep | adopt | revoke | skip.
-spec backoff_ms(Attempt :: pos_integer()) -> pos_integer().   %% 5000, 10000, ... cap 300000
-spec format_status(map()) -> map().
%% constants: UNIT_DEADLINE_MS 4000, PAUSE_MS 20, MAX_QUEUE 4096, BACKOFF_BASE 5000, BACKOFF_CAP 300000
```
Member unit: (1) `acquire(U, now+4000)` (busy → `busy += 1`); (2) `current(U)`: `{ok, R}` → keep; `{ok, _}` → `revoke/3`, on failure `requeue(U, [R])`; `none` → `list_occupants(R)` → `decide`: adopt → `adopt/2`, revoke → `revoke/3`, skip; (3) `release(U)` in an `after`. `/api/locate` HTTP contract unchanged.

## Tests required
- `geo_xmpp_admin_tests.erl`: exact constant documents + exactly their variables; `parse_list_rooms` list → jids, `rooms: null` → [], element without jid → bad_response, 401, 503, 400, non-JSON; `parse_list_members` OWNER/ADMIN/OUTCAST dropped, MEMBER kept, dups removed, `room_not_found`, malformed → bad_response; `parse_list_occupants` resources stripped + deduped, null jid → bad_response, `room_not_found`.
- `geo_membership_tests.erl`: `adopt` no row → ok then `current` = R, pending []; existing row → `{error, exists}` unchanged; owner not running → `{error, unavailable}`; `init` casts `request_sweep` (dummy registered `geo_reconcile` receives it).
- `geo_reconcile_tests.erl` (meck `geo_xmpp_admin`, `geo_membership`, `geo_room_access`): `decide/3` all five rows; `backoff_ms` sequence + cap; non-cell/foreign/lobby → 0 list calls; non-u+hex members and owner → 0 lock and 0 revoke; tracked elsewhere → revoke, on failed → requeue([R]); untracked + occupant → adopt, 0 revoke; untracked + `list_occupants` error → skip; busy lock → counted, 0 admin calls for that member; `unavailable` mid-room → room back at front, timer = backoff, exactly one `reconcile_deferred` across two failures, reset after success; queue dedupe; 4097th room → one `reconcile_queue_full` `dropped => 1`; `release` on every path incl. raising `revoke/3`; `init` makes no admin call; `format_status` and `sys:get_status` contain no user/room binary; forced crash exits `reconcile_failed`; every log event atoms/integers only.
- `geo_room_access_tests.erl`: slow-path grant and load-to-revoke each cast `room_loaded(R)` exactly once; fast path and failed load never; call sequences otherwise byte-identical.
- `geo_config_tests.erl`: `reconcile/0` default, bounds, non-integer/string → `bad_config` naming the key only.
- `geo_locate_SUITE.erl` group `reconcile`: `reconcile_revokes_absent_after_restart`; `reconcile_adopts_present_then_move_revokes` (ADR-021 AC10 residual); `reconcile_unknown_memberships` (loaded `g7_` room with W absent + V occupant, lobby with alice + a u-hex member, a foreign-domain room → W revoked, V adopted, 0 list_affs/set_none on lobby/foreign, 0 set_none with the owner JID); `reconcile_tracked_stale_room`; `reconcile_skips_unloaded`; `reconcile_on_load` (U locates B on slow path → 200 < 2 s, within 3 s `affs(W) == []`, U keeps B); `reconcile_races_live_locate` (`slow_member`, `sweep_now()` during U's locate → `affs(U) == [B]`, 0 set_none on B); `reconcile_list_users_fail_safe`; `reconcile_mim_down_at_boot` (`http503`, health 200, exactly one `reconcile_deferred`, then `reconcile_done` within 12 s, app never restarted); `reconcile_owner_restart_sweeps`. Log scan over the group: no room JID, sub, `g7_`, admin body, `muc.`; no `room_revoke_failed`/`membership_*` except where asserted.

## Acceptance criteria ([LIVE] = orchestrator, rebuilt geo_service image)
- AC1 eunit, ct, dialyzer (0), fmt --check; web untouched, npm typecheck/lint/test still pass.
- AC2 `-spec` on new exports; `geo_reconcile` supervised with `format_status/1` and guarded callbacks; no JID/room/admin body/exit reason logged (CT scan); `init/1` no admin call.
- AC3 U1-A rule exact (unit + CT); a live locate for the same user never undone; lobby, foreign rooms, owner never touched.
- AC4 startup/readiness independent; MongooseIM down at boot → one `reconcile_deferred`, recovery without restart.
- AC5 reconcile on load revokes a stale untracked member within seconds; the triggering locate not slowed.
- AC6 [LIVE] fresh identity at B (not joined); `docker compose restart geo_service` → within 30 s `listRoomAffiliations B` = owner only + one `reconcile_done` with `revoked >= 1`; locate C → user's `muc_room_aff` count 1.
- AC7 [LIVE] script identity joins B; restart geo_service → B still lists the user, no 321 over 60 s; move to C → 321 for B, count 1.
- AC8 [LIVE] X at B; `docker compose restart mongooseim geo_service`; X locates C → 200; Y locates B → within 5 s `listRoomAffiliations B` = owner + Y only.
- AC9 [LIVE] `mongooseimctl muc listRooms --mucDomain muc.chaterl.localhost --from nearby-rooms@chaterl.localhost` lists a loaded `g7_` room (shape recorded, cell masked).
- AC10 [LIVE] `stop mongooseim`, restart geo_service → health 200, ready 200, one `reconcile_deferred`; `start mongooseim` → `reconcile_done` within 3 min; RestartCount 0.
- AC11 [LIVE] lobby `muc_room_aff` rows unchanged after every test.
- AC12 [LIVE] geo_service logs 0 hits for cell-centre digits, `g7_`, `eyJ`, `xp1_`, `muc.chaterl`, test localparts outside `session_created`; `reconcile_*` lines counts/atoms only; MongooseIM `muc_admin_query` 0.
- AC13 [LIVE] cleanup as in 3f-2 AC13; `muc_room_aff` = 3 lobby rows; `listUsers` = baseline.

## Risks / watch-outs
- U1-A overrides U2-A for absent users at restart (ADR-022 must say so).
- `listRooms` silently drops a loaded room not answering within 100 ms and costs N+1 SQL per call (once per sweep); a dropped room waits for the next sweep/MongooseIM restart. Scale before Phase 6 or with 3g.
- Few-ms race between the occupancy read and `set_none`: a user rejoining in that window sees "removed" + "Join again". Accepted.
- Dev edge (same identity, two tabs, different cells, untracked): an arbitrary room adopted, the other revoked.
- The reconciler holds a user's lock ≤ 4 s.
- The fake lists loaded rooms whatever `from` is; real MongooseIM hides rooms without our owner (not ours anyway).
- First sweep after a long deployment may issue many revokes — serial and paced.
- On-load casts may burst after a MongooseIM restart — deduped, capped at 4096.
- The geo_membership → geo_reconcile cast at first boot is a no-op by design; don't add a start-order dependency.
- MongooseIM `loglevel` stays ≥ warning.

## Out of scope
Periodic sweeps / expiry / idle deletion / MAM purge / `geo_rate` (Phase 4); loading unloaded rooms at startup (U2-B); Mongo `rooms` as a source; Postgres; opaque names (3g); web; MongooseIM config; account deletion; the httpc-manager re-apply follow-up.

## Proposed CLAUDE.md changes (user-owned; list only)
- Privacy: "geo_service reconciles cell-room memberships on start and whenever it loads a room (`geo_reconcile`). Every room load goes through `geo_room_access:load_room/3`; never load or grant a room by another path."
- Privacy: "Admin API responses that list occupants or affiliations carry user JIDs: never log them (same rule as request bodies)."
- Commands (optional): `MSYS_NO_PATHCONV=1 docker compose exec geo_service /opt/geo_service/bin/geo_service eval 'geo_reconcile:sweep_now().'` runs a reconciliation by hand (prints counts only).
