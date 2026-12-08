# Plan: Slice 4c — Membership lifecycle (expiry, periodic sweep, faster ghost reaping)

Status: PLANNED by supervisor 2026-12-07 (HEAD 681fb9d). Server + MongooseIM config only; no web change. Writes **ADR-027**. Phase context: `phase-4-breakdown.md` §4c.

**User decisions (2026-12-07):** U1-A (expiry window N = 30 min → `membership_expiry_ms` default 1 800 000), U2-A (mod_ping `ping_interval = 30`, `ping_req_timeout = 15`: first ping at 45 s, kill at 60 s), U3-A (sign-up orphan accounts in a separate slice 4c-2 right after 4c; out of scope here).

## Goal
A cell-room membership ends a bounded time after the user stops being there, not "at the next move" (ADR-021 U2-A). geo_service expires tracked memberships whose holder is no longer in the room, caps the `geo_membership` table, and runs a periodic reconcile sweep so rooms loaded behind its back (IQ-restore bypass) are cleaned within one interval. MongooseIM reaps orphaned c2s sessions ("ghosts") in ~60 s instead of 124 s, so ghosts no longer keep a membership alive or hold a nickname long.

## Context
- ADR-021 (U2-A overridden; decision 9 asked for this slice; "revoke before removeUser" recorded here); ADR-022 (D8 lands: queue generalised + periodic sweep); ADR-024 (no heartbeat locate stays — occupancy is the guard); ADR-025 (amended: the expiry tick lives in `geo_reconcile`, not `geo_membership`); ADR-026 (separate table, unchanged); ADR-010 amendment (mod_ping values, `timeout` rule); ADR-023 (IQ-restore residual bounded, not closed).
- Code touched: `geo_membership.erl`, `geo_reconcile.erl`, `geo_config.erl`, `geo_service_sup.erl`, `geo_service.app.src`, `infra/mongooseim/mongooseim.toml.tmpl`; tests `geo_membership_tests`, `geo_reconcile_tests`, `geo_config_tests`, `geo_wiring_tests`, `geo_locate_SUITE` (+ `geo_fake_mim` if a call counter is missing). Untouched: `geo_room_access.erl` (`revoke/3` reused), `geo_xmpp_admin.erl` (`list_occupants/3`, `set_none/4` exist).

### Verified facts (MongooseIM 6.2.1)
1. mod_ping (`mim621/src/mod_ping.erl` 89–108 + handlers): `ping_interval`/`ping_req_timeout` positive integers in seconds (`timer:seconds/1`). `user_send_packet` re-arms `{timeout, ping}` to `ping_interval` on every client packet (pongs included); on fire, `ping_c2s_handler(ping)` waits `ping_req_timeout` then sends the ping, then waits `ping_req_timeout` again then `kill`. With 30/15: first ping 45 s after the client's last stanza, silent client killed at 60 s; a live client's pong re-arms every 45 s. Rule `timeout 150 s > 30 + 2×15 = 60 s` holds. Options read at module start → apply with a container recreate (ADR-010 amendment procedure).
2. Admin account schema: `listUsers(domain)`, `countUsers`, `checkUser(user): {exist, message}`, `removeUser(user)` (only relevant to U3).
3. Established (ADR-021/022): `listRoomUsers` → `room_not_found` for an unloaded room (which has no occupants); NONE for a non-occupant member sends no presence (no 321); `removeUser` keeps MUC affiliations.

## User decisions
- **U1 Expiry window N** (overrides ADR-021 U2-A). N runs from the last successful locate or the last expiry check that found the user in the room. Occupants are never expired. Worst case lingering: N + tick (60 s) + ghost reap (60 s) + queue delay.
  - A. 30 min (recommended) · B. 15 min · C. 2 h · D. 24 h.
  - After expiry a reconnect is refused once (`registration-required`) and the ADR-020 recovery runs one locate and rejoins (known one-frame "You can't open this room." flash).
- **U2 Ghost reaping (mod_ping)**: A. `ping_interval = 30`, `ping_req_timeout = 15` (recommended; kill at 60 s, ping every 45 s) · B. keep 60/32 (124 s) · C. 20/10 (risks killing slow mobile clients).
- **U3 Sign-up orphan accounts** (pre-existing, 4b carry-forward): A. separate small slice 4c-2 right after 4c (recommended) · B. full fix folded into 4c · C. only logging + comment in 4c.
  - 4c-2 sketch: (1) log `session_rollback` with `step => register`, `reason => unavailable | bad_response | rejected`; (2) delayed second `removeUser` at ~+30 s and +120 s, owned by a supervised worker (could reuse 4c's unit queue as `{remove_account, Localpart}`; `not_found` = done); (3) correct `geo_session.erl:11-13` comment; (4) optionally a longer register timeout. Rejected: a `listUsers` × `profiles` sweep (O(all users), races in-flight sign-ups).

## Supervisor decisions (ADR-027; user may override)
- **D1** Rows become `{UserJid, Current, Pending, ActiveMs}`. `ActiveMs` = monotonic ms of the owner's clock (may be negative; 0 never means "empty", ADR-026 fact 6). Set by `settle` (every locate), `adopt`, and `refresh` (expiry check found the user an occupant). Name `active_ms` (not `lastLocateMs`).
- **D2** The tick lives in `geo_reconcile` (owns all timers and admin work); it reads `geo_membership`'s protected table through new caller-side read functions. `geo_membership` stays map/ETS only. Amends ADR-025's tree comment.
- **D3** One queue, tagged units: `{room, RoomJid}` and `{expire, UserJid, RoomJid, Cutoff}` share the FIFO, the 4096 cap, 20 ms pacing and backoff. Dedupe key `{room, R}` / `{expire, U, R}`, first queued wins. At most 512 expiry units added per tick.
- **D4** Expire unit runs under the user's lock with a 4 s deadline:
  1. Read the entry. No row or `current ≠ Room` → `gone`, no admin call.
  2. Retry `pending` revokes via `geo_room_access:revoke/3`, then `prune_pending` the successful ones (closes the leak where a permanent occupant's pending rooms were only retried on a locate).
  3. Not forced and `active_ms >= Cutoff` → `fresh`.
  4. `list_occupants(Room)`: occupant → `refresh`, `kept`; not occupant → `revoke` then `forget`, `expired`; `room_not_found` → `forget` without loading, `expired`; other error → `skipped` (fail safe); `unavailable` → unit back to the queue front with backoff.
  5. A row is deleted only when `current` and every pending room are revoked or inert; otherwise it stays, next tick retries (`failed`).
- **D5** Unloaded rooms are not loaded to expire. The inert membership is revoked when the room next loads (on-load reconcile via `load_room/3`, or the periodic sweep after an IQ restore: untracked + not occupant → revoked).
- **D6** Periodic sweep: after a sweep finishes, `list` is re-armed at `reconcile_sweep_interval_ms` (default 900 000) unless a list timer is already armed. On-load drains never re-arm it. Backoff unchanged. Steady-state cost: 1 `listRooms` + 1 `listRoomAffiliations` per loaded cell room + 1 `listRoomUsers` per untracked member.
- **D7** Hard cap `membership_max_rows` (default 100 000). Inserts never refused. Each tick, if `size > max`, the oldest `min(size − max, 512)` rows by `active_ms` are queued as forced units (`Cutoff = force`: window skipped, occupancy guard kept). One `membership_table_full` warning per tick while over (`rows`, `max_rows` integers). Occupants can't be evicted (bounded by MongooseIM `max_connections`).
- **D8** 3f-3 carry-forwards fixed: (a) timer messages carry their ref (`{timer, Kind, Ref}`), a non-matching ref is ignored; (b) a deadline exhausted before the first admin call after a late lock grant is `busy`, not `retry` (no false `reconcile_deferred`/backoff).
- **D9** "Revoke before removeUser" recorded, not built: any future account deletion revokes `current` and `pending` under the user's lock, `forget`s, then `removeUser`. Backstop: a forgotten revoke heals at the next periodic sweep. The session-rollback `removeUser` is exempt (never located, no memberships).
- **D10** Ops hook `geo_reconcile:expire_now(WindowMs)`: queues expiry units with `Cutoff = now − WindowMs`, drains, answers with expiry counts (counts only). Same pattern as `sweep_now/0`.

## Steps
1. **`geo_membership.erl`**: 4-tuple row; `entry()` gains `active_ms := integer()`. `settle_entry/2` → `settle_entry/3` (`NowMs`), every clause sets `active_ms`; `requeue_entry/3` keeps it. `adopt` inserts `{U, R, [], Now}`. `current/1`, `lookup/1`, `insert/2` follow the new shape. New guarded `handle_call`s (ETS only): `refresh/2` (only if `current = Room`), `prune_pending/2`, `forget/2` (only if `current = Room` and `pending = []`). New caller-side reads: `entry/1`, `expiry_candidates/2` (`ets:select/3` with limit), `size/0`, `oldest/1`. `format_status/1` unchanged (counts). Module comment: rows, expiry by `geo_reconcile`, ADR-027.
2. **`geo_reconcile.erl`**: `cfg()` gains `sweep_interval_ms`, `expiry_ms`, `expiry_tick_ms`, `max_rows`. Queue of `unit()` with keyed dedupe (D3); `room_loaded/1` enqueues `{room, R}`; `enqueue_all` checks `is_room_jid` for both kinds and `is_pseudonym` for expire units; `retry_room` → `retry_unit`. Expiry tick timer (D2, D7), expire unit (D4, D5) with pure helpers, separate expiry counts, `expire_now/1` with its own waiters. Periodic re-arm in `finish/1` for sweeps only (D6); ref-tagged timers + late-grant `busy` (D8). `format_status/1` adds nothing identifying (`queued`, `attempt`, `sweeping` only). Extend module comment.
3. **`geo_config.erl`** `reconcile/0` validates and returns (errors `{bad_config, Key}`; widen `reconcile_cfg()` and error type):

   | Map key | App env key | Range | Default |
   |---|---|---|---|
   | `start_delay_ms` | (existing) | 0..3 600 000 | 5000 |
   | `sweep_interval_ms` | `reconcile_sweep_interval_ms` | 100..86 400 000 | 900 000 |
   | `expiry_ms` | `membership_expiry_ms` | 1 000..604 800 000 | 1 800 000 (U1-A) |
   | `expiry_tick_ms` | `membership_expiry_tick_ms` | 100..3 600 000 | 60 000 |
   | `max_rows` | `membership_max_rows` | 100..10 000 000 | 100 000 |
4. **`geo_service.app.src`**: env defaults for the four new keys (ADR-027 comment). Not in `sys.config.src` or `.env` (ADR-026 convention).
5. **`geo_service_sup.erl`**: `reconcile_cfg/2` passes the new keys. Child order unchanged.
6. **`mongooseim.toml.tmpl`** (per U2): `ping_interval`/`ping_req_timeout`; update both comments (92/124 → 45/60 for U2-A; rule `timeout > ping_interval + 2 × ping_req_timeout`). `timeout = 150000` unchanged.
7. **Docs** (below).

## Interfaces
```erlang
%% geo_membership
-type entry() :: #{current := binary(), pending := [binary()], active_ms := integer()}.
-spec settle_entry(entry() | none, Room :: binary(), NowMs :: integer()) -> {entry(), Revoke :: [binary()]}.
-spec entry(UserJid :: binary()) -> {ok, entry()} | none.                      % caller read
-spec refresh(UserJid :: binary(), Room :: binary()) -> ok | {error, changed | unavailable}.
-spec prune_pending(UserJid :: binary(), Revoked :: [binary()]) -> ok | {error, unavailable}.
-spec forget(UserJid :: binary(), Room :: binary()) -> ok | {error, changed | unavailable}.
-spec expiry_candidates(CutoffMs :: integer(), Max :: pos_integer()) -> [{binary(), binary()}].
      %% rows with active_ms < CutoffMs orelse pending =/= []; caller read; never raises (badarg -> [])
-spec size() -> non_neg_integer().
-spec oldest(N :: non_neg_integer()) -> [{binary(), binary()}].              % ascending active_ms

%% geo_reconcile
-type unit() :: {room, binary()} | {expire, User :: binary(), Room :: binary(), Cutoff :: integer() | force}.
-type expiry_counts() :: #{expired | kept | fresh | gone | failed | busy | skipped := non_neg_integer()}.
-spec expire_now(WindowMs :: non_neg_integer()) -> {ok, expiry_counts()} | {error, busy}.
-spec expire_precheck({ok, geo_membership:entry()} | none, Room :: binary(), integer() | force) ->
          gone | fresh | check.                                               % pure
-spec expire_verdict(boolean() | room_not_found | unknown) -> keep | revoke | forget | skip.  % pure
```
- Timer messages `{timer, list | work | tick, reference()}`.
- New log events (atoms/integers only): `membership_expiry_done` (notice; when the queue drains and any of expired/kept/failed/busy/skipped > 0; all seven counters); `membership_table_full` (warning; `rows`, `max_rows`). Existing events unchanged; revoke failures keep `room_revoke_failed`; a unit exception logs `reconcile_failed` with `step => expire`, `reason => Class`.

## Tests required
- **geo_membership_tests**: `settle_entry/3` sets `active_ms` in all three clauses; `requeue_entry/3` keeps it; `adopt` sets it; `refresh` only on matching `current` (`changed` otherwise); `forget` refuses when `current` differs or `pending ≠ []`; `prune_pending` removes only listed rooms, no-op without row; `expiry_candidates` returns stale and pending rows, never fresh, respects `Max`, survives negative timestamps; `oldest/1` order; `size/0`; `entry/1`/`current/1` with 4-tuple; reads during owner restart → `none`/`[]`; `format_status` and forced crash hold no JID/room.
- **geo_reconcile_tests** (meck): pure `expire_precheck`/`expire_verdict` tables; units — occupant → `refresh`, no `set_none`; non-occupant → `set_none` then `forget`; `room_not_found` → `forget`, no `create_room`/`configure_room`; `unavailable` → unit back to front, backoff armed, row kept; busy lock → `busy`, row kept, next tick re-queues; moved/refreshed since queued → no admin call; pending revoked first, failed pending revoke keeps row with remaining pending; forced unit skips window not occupancy. Dedupe of `{expire,U,R}`; shared 4096 cap; ≤ 512 per tick. Cap: `size > max` queues oldest excess forced, `membership_table_full` once per tick. Periodic sweep re-armed after sweep, not after on-load drain, doesn't stack with `sweep_now`. Stale timer ref ignored. Late grant with < 250 ms left → `busy`, no `reconcile_deferred`. `expire_now(0)` answers counts. Every captured event: no `u<hex>@`, no `r_`+26, no `muc.`.
- **geo_config_tests**: defaults, both bounds, one out-of-range per new key → `{bad_config, Key}`; non-integers rejected.
- **geo_wiring_tests**: supervisor passes the five reconcile keys.
- **geo_locate_SUITE**: `start_app` sets expiry 604 800 000, tick 3 600 000, sweep 86 400 000 so existing cases keep their call sequences. New group `expiry` (reconciler running; expiry 1 500 ms, tick 200 ms): `expiry_revokes_non_occupant`; `expiry_keeps_occupant` (`set_occupant`, 3 windows, no `set_none`); `expiry_after_occupant_leaves`; `expiry_vs_live_move` (move to B just before tick: A revoked by the move, B kept); `expiry_unloaded_room_forgets_without_load` (fake `reset/0`, row gone, 0 `create_room`); `expiry_mim_down_backoff` (`http503` → row kept, expires after recovery); `periodic_sweep_revokes_iq_restored` (sweep 500 ms; untracked member put into a room loaded behind geo_service's back with `load_room/1` + `put_aff/2`; revoked within ~1 s without `sweep_now`); `expiry_logs_clean`.

## Acceptance criteria
- [ ] AC1 `rebar3 eunit`, `rebar3 ct`, `rebar3 dialyzer` (0 warnings), `rebar3 fmt --check` clean.
- [ ] AC2 a tracked non-occupant member is revoked and its row deleted within N + tick.
- [ ] AC3 an occupant is never revoked by expiry; `active_ms` refreshed; no `set_none` in the fake's log.
- [ ] AC4 a row whose current room is unloaded is forgotten with no create/configure/exit call.
- [ ] AC5 a locate never loses to an expiry unit: the user ends in the moved-to room with exactly one membership.
- [ ] AC6 MongooseIM down → rows kept, one `reconcile_deferred` per streak, expire after recovery.
- [ ] AC7 the periodic sweep runs every `reconcile_sweep_interval_ms` without restart and revokes untracked non-occupants in rooms geo_service didn't load.
- [ ] AC8 above `membership_max_rows` the oldest non-occupant rows are evicted (forced) and `membership_table_full` logged once per tick.
- [ ] AC9 no log event, `sys:get_status` or crash report contains a user JID, room name or cell; new events atoms/integers only.
- [ ] AC10 a bad value for any new key stops the app with `{bad_config, Key}` and never prints the value.

### [LIVE] (orchestrator)
Rebuild geo_service and `docker compose up -d --force-recreate mongooseim geo_service` (then re-run `infra/mongooseim/dev-seed.sh` if the lobby needs it). Drive from a scratchpad Node script; credentials in scratchpad files, never printed. Eval: `MSYS_NO_PATHCONV=1 docker compose exec -T geo_service /opt/geo_service/bin/geo_service eval 'geo_reconcile:expire_now(0).'`. Read affiliations/occupants with `mongooseimctl muc listRoomAffiliations|listRoomUsers --room <r>`; mask room names as `<rA>`. Session bucket: every dev client is the Docker gateway (172.20.0.1); burst 10 then 1/min, reset only by a geo_service restart → at most 6 fresh identities before L7's restart. Keep moves between A and B (81.7 m).
- [ ] L1 mod_ping (U2-A): a raw client answering pings and sending nothing else gets the first server ping 40–50 s after its last stanza, the next ~45 s later; a client ignoring pings is closed at 55–65 s.
- [ ] L2 non-occupant expiry: X locates A, never joins; `expire_now(0)` → `expired ≥ 1`; `<rA>` affiliations lack X, X's `muc_room_aff` count 0; X joining → `registration-required`; X locates A again (200) and can join.
- [ ] L3 occupant kept: Y locates A, joins, stays connected answering pings; `expire_now(0)` → `kept ≥ 1`; Y still member and occupant; Y receives no 321.
- [ ] L4 clean leave: Y sends unavailable and closes; `expire_now(0)` → `expired ≥ 1`; Y's count 0; Y saw no 321 while connected.
- [ ] L5 ghost: Z locates A, joins, socket destroyed with no `</close>` and no WS close frame. Immediately `expire_now(0)` → `kept`. Poll `listRoomUsers`: ghost gone at 55–70 s after Z's last stanza. Then `expire_now(0)` → `expired`.
- [ ] L6 pending and forced paths: CT only (not checkable live).
- [ ] L7 IQ restore + periodic sweep (~15 min wait; run other checks meanwhile): V locates A and leaves without joining. `docker compose restart mongooseim geo_service` (rooms unloaded, V untracked). **A fresh test identity (not alice; `.env` is never read)** sends a disco#info IQ to `<rA>`, loading the room; `listRoomAffiliations <rA>` lists V. Within `reconcile_sweep_interval_ms` + 60 s after the post-restart `reconcile_done`, a second `reconcile_done` with `revoked ≥ 1` appears without a manual sweep, and `<rA>` lacks V; the two `reconcile_done` timestamps are 15 min ± 30 s apart.
- [ ] L8 logs: 0 hits for `r_[a-z2-7]{26}`, `REDACTED:room`, `muc.chaterl`, `u4pruy`, A/B centre digits, `eyJ`, `xp1_`, test localparts (except `session_created`); `membership_expiry_done`/`reconcile_done` integers only; `sys:get_status(geo_reconcile)` and `(geo_membership)` counts only; MongooseIM `muc_admin_query` count 0.
- [ ] L9 cleanup: test identities + profiles removed; test rooms loaded via the owner and deleted; Mongo room docs deleted; `muc_room_aff` = 3 lobby rows; `listUsers` = alice, bob, nearby-rooms + the owner's two accounts.

## Docs
- **ADR-027 "Membership lifecycle: expiry, periodic sweep and faster ghost reaping"**. Status: amends ADR-021 (U2-A overridden by U1; decision 9 done), ADR-022 (D8: tagged queue, periodic sweep, timer refs, late-grant busy), ADR-025 (tick in `geo_reconcile`), the ADR-010 amendment (mod_ping per U2); bounds the ADR-023 IQ-restore residual. Body: U1–U3, D1–D10, verified facts, privacy statement (worst case N + ~2 min after the last session leaves; the table holds no cells), "revoke before removeUser" rule. Residuals: occupancy race (a user rejoining between the read and `set_none` sees "removed" and is recovered); an inert membership in a never-reloaded room stays in Postgres until 4d-1; a permanently failing revoke retried every tick (one `room_revoke_failed`/min); `listRooms` N+1 SQL every 15 min bounded by 4d-1; an idle open tab keeps its membership indefinitely by design; geo_service sees no leave events. Live evidence later (orchestrator).
- **ROADMAP**: Phase 4 tick 4c (orchestrator). Resolve carry-forwards: 3f-2 "expire the last membership… bound the ETS"; 3f-3 "feed expiry into the reconcile queue" + timer-ref + late-grant items; 3f-3 ghost item (U2-A); 3g IQ restore (bounded, not closed); 4a "no heartbeat". Add "Carry-forward from 4c" (residuals, 4c-2 if U3-A).
- **ARCHITECTURE**: tree comments for `geo_membership` (rows with `active_ms`, cap) and `geo_reconcile` (expiry tick/units, periodic sweep); "Status (Phase 4c)" paragraph; modules-table rows; in "Moving" replace "A heartbeat locate is deferred to slice 4c" with the occupancy-guard explanation.
- **CLAUDE.md proposals** (user-owned, list only): command `... eval 'geo_reconcile:expire_now(0).'`; rules "`removeUser` keeps MUC affiliations: revoke `current` and `pending` under the user's lock before deleting an account" and "memberships end N after the last activity; never add a path that grants membership without `geo_membership:settle/2` or `adopt/2`".

## Risks
- Expiring someone still there: the occupancy read (inside the lock, right before deciding) is the only guard; `room_not_found` = not occupant; any other error = skip, never revoke.
- Ghosts inflate occupancy: ≤ 1 tick delay with U2-A, 2 with U2-B.
- Lock contention: a unit holds a user's lock ≤ 4 s; a live locate (8 s deadline) always gets it. Don't lengthen `UNIT_DEADLINE_MS`.
- Queue starvation: 4096 shared slots; keep the 512-per-tick cap; overflow logs `reconcile_queue_full` once per streak.
- Protected table read in the reconciler: `expiry_candidates/2` catches `badarg` → `[]`; `select` with a limit, never `tab2list`.
- Monotonic time is negative: no 0 sentinel; use `force`.
- Privacy: reconciler state/units/messages now hold user+room pairs; `format_status/1` and guarded callbacks cover them; unit exceptions log the class only.
- CT config regression: every existing `start_app` sets long expiry/tick/sweep values.
- mod_ping needs a container recreate; all rooms unloaded afterwards; run L1 first.
- N1 flash ("You can't open this room." one frame on recovery) is a known 3f-1 carry-forward; don't fix here.

## Out of scope
Web changes, heartbeat locate; idle room deletion, room-keyed lock, janitor (4d-1); MAM purge (4d-2); account deletion; orphan-account fix (4c-2 under U3-A); aligning `geo_rate` with the tracker; other 3f-3 reconcile nits (double `rooms` count on re-list, `attempt` reset in `listed/2`, `sweep_now` mid-sweep semantics); service-disco restriction (Phase 6); changing `mod_websockets` `timeout` or `ping_rate`; new dependencies.
