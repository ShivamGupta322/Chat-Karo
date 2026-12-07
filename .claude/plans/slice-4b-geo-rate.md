# Plan: Slice 4b — `geo_rate`: token buckets, impossible-jump check, client IP

Status: PLANNED by supervisor 2026-12-06 (HEAD 225f7c2). First server slice of Phase 4. Writes **ADR-025** (P4-1-A, no per-cell processes) and **ADR-026** (geo_rate). Server + small client part. No MongooseIM, Mongo schema or index change. Phase context: `phase-4-breakdown.md` §4b.

**User decisions (2026-12-06):** R1-A (sign-ups per IP: burst 10, then 1/min), J1-A (on 409 leave the old room, retry automatically), J2-A (360 km/h = 100 m/s, checks skipped when the last accept is ≥ 1 h old), P1-A (pseudonymised keys, per-boot HMAC key in the table). J3-A (jump check always on, no dev switch) and C1 (the proposed copy) taken as recommended.

## Goal
- Per-user token bucket on `POST /api/locate` → 429 + `retry-after` over the limit.
- Impossible-jump check: new cell centre vs the user's last accepted cell centre and time; faster than the allowed speed after a quantisation allowance → 409 `implausible_move` + `retry-after`.
- Per-client-IP buckets on `POST /api/session` and `POST /api/session/renew`; client IP = peer, plus the right-most untrusted `X-Forwarded-For` hop when the peer is a trusted proxy.
- State in a public ETS table owned by a supervised `geo_rate`, updated atomically from the request process; periodic sweep bounds it; a restart empties it (fail open). Client maps 429 to existing retries and shows a new "too far" state for 409. Nothing logs an IP, sub, cell or room.

## Context
- Roadmap Phase 4 item "`geo_rate`…"; depends on 4a cadence (ADR-024: ≤ 1 automatic locate per 10 s). Closes ADR-024's "do not deploy between 4a and 4b"; mitigates (not closes) the ADR-023 spoofing residual; lands the session limit of ADR-017 D6 / ADR-019 (Phase 6 keeps `auth.max_users_per_domain`).
- Builds on ADRs 005 (last cell centre + timestamp in ETS), 018 (guarded handler, order), 019 D3 (centre only; allowance ≈ 215 m), 020 (grant before 200; 8 s deadline), 021 (per-user lock, `format_status/1`, atom-only logs), 022 (reconciler doesn't go through HTTP), 023, 024.
- Server touched: `geo_service/src/{geo_service_app,geo_service_sup,geo_config,geo_http_locate,geo_http_session,geo_http_session_renew,geo_http_reply,geo_room_access}.erl`, `geo_service.app.src`, `config/{sys.config.src,shell.config}`; new `geo_rate.erl`, `geo_move.erl`, `geo_client_ip.erl`; `docker-compose.yml`, `.env.example`.
- Web touched: `web/src/api/locate.ts`, `web/src/geo/roomAssigner.ts`, `web/src/components/AreaPanel.tsx`, `web/src/state/{identity,identityController}.ts`, `web/src/ui/text.ts`. `tokenManager.ts` unchanged (429 already retries).
- No new dependency (`crypto` listed; `inet` from kernel).

## Verified facts
1. Locate order today (`geo_http_locate.erl`): `init` 405 → `authenticate` 401 → `sub_check` → `query_check` 400 → `read` (415/413/400) → `guarded` (`cell_for`, `geo_room_name:room_id`, `geo_store:touch_room`, `geo_room_access:assign` in one try/catch). Session/renew: 405 → `read` → `guarded`.
2. `assign/3` takes the per-user lock first, then grant/settle/revoke/requeue inside (`geo_room_access.erl:44-76`); FIFO lock ≤ 4 waiters (`geo_membership.erl:28-30`); `geo_membership` table is `protected` (`:148`).
3. Listener is IPv4 only (`geo_config:parse_ip/1` accepts `inet:ip4_address()`); compose `GEO_HTTP_IP=0.0.0.0`, published `127.0.0.1:8080` → `cowboy_req:peer/1` is always IPv4; IPv6 only via XFF.
4. Dev proxy sends no XFF: `vite.config.ts` `'/api/'` → `http://127.0.0.1:<GEO_HTTP_PORT>`, `changeOrigin:false`, `xfwd:false`; `vite.apiProxy.ts` forces 127.0.0.1.
5. Live (2026-12-06, read-only): a host TCP connection to `127.0.0.1:8080` appears in the container's `/proc/net/tcp` from `0x010014AC` = **172.20.0.1** (the `chaterl_default` gateway; subnet 172.20.0.0/16; geo_service 172.20.0.5). Under Docker Desktop every dev client shares one peer IP. The subnet can change when the network is recreated.
6. `ets:update_counter` thresholds (host OTP 28): `ets:update_counter(T, K, [{2,-1,Now,Now-1},{2,I+1}], {K,Now})` → `[999,1100]` on an empty key (Now=1000, I=100); second call `[1099,1200]`; at Now=5000 clamps to `5100`. **`erlang:monotonic_time(millisecond)` was −576 460 750 274: negative, so 0 must never mean "empty".**
7. Geometry oracles (Node haversine, R = 6 371 008.8 m): A u4pruyd centre (57.64869689941406, 10.407485961914062); B u4pruye centre (57.64869689941406, 10.408859252929688); C gcpvj0d centre (51.50733947753906, −0.1284027099609375). A↔B **81.71 m**; A↔C **960 978 m** (≈ 961 km); p7 diagonal (equator) **215.95 m** (152.70 × 152.70); p6 **1 365.82 m** (1 221.62 × 610.81); p5 **6 910.55 m**. At 100 m/s A→C needs 9 608 s ≈ 2.67 h (> a 1 h reset, so the reset decides).
8. Client today: `UNAVAILABLE_STATUSES = {500,502,503,504}` (`locate.ts:36,53`) → 429/409 become `bad-response`; `parseRetryAfter` 1–4 digits, clamps 300 s (`http.ts:57,70-73`); assigner `failed.room` always null (`roomAssigner.ts:18,95-96`); `desiredRoomJid = assignment.room?.jid` (`Chat.tsx:48`); `mapCreateError` 429 → `'failed'` (`identityController.ts:33-45`).
9. Token manager: 401 = identity-invalid; `TERMINAL_HTTP = {400,404,405,413,415}` → failed; every other status incl. 429 → `scheduleRetry(max(retry-after, backoff))` (`tokenManager.ts:66,163-177`). Renew 429 needs only a test.
10. CT suites reuse identities: `geo_locate_SUITE:edges` (`:322-333`) locates (90,180), (−90,−180), (0,180), (0,−180), (0,0) with one token; `validation` many requests with one token; `geo_session_SUITE` many sessions from 127.0.0.1 → generous limits + fresh subs where one identity jumps.
11. ADR-005 already specifies "only the last cell centre + timestamp in ETS"; PROJECT.md:69 says "> ~300 km/h"; the ARCHITECTURE tree still lists `geo_room_sup`/`geo_room`/`geo_room_registry` (superseded by P4-1-A).
12. Config pattern: app-env default in `geo_service.app.src`, validated by `geo_config` (the only env reader), e.g. `reconcile_start_delay_ms`.
13. Cowboy joins duplicate headers with ", " (ADR-018 D1) — applies to XFF.
14. Bundle baseline 277 427 B → ceiling **281 427 B**.

## Decisions (supervisor)
1. **ADR split**: ADR-025 = P4-1-A (no per-cell processes; single supervised workers + room-keyed lock; reasoning; tree) — short, cited by 4c/4d. ADR-026 = geo_rate.
2. **`geo_rate` has its own table**, not `geo_membership`'s: different lifetimes (last cell ~1 h vs membership until 4c expiry), write paths (lock-free `update_counter` vs serialised calls; making `geo_membership` public would weaken ADR-021), failure domains (a `geo_rate` crash must not wipe memberships / trigger a sweep; a membership restart must not reset buckets). Alignment: the jump row is written where `settle` happens — after a successful grant, under the same user lock. 4c's `lastLocateMs` stays in `geo_membership`.
3. **Table**: one `public, named_table, set, {write_concurrency, true}` table `geo_rate`, owned by the registered `geo_rate` gen_server (`permanent`, shutdown 5000), child after `geo_mongo_sup`, before `geo_membership`. Rows: `{{bucket, Kind, PKey}, Tat}` (`Kind ∈ locate | session | renew`, Tat = monotonic ms); `{{move, PKey}, Geohash, AcceptedMs}`; `{{stat, Kind}, Count}` (`locate | session | renew | jump`); `{'$cfg', Cfg}` (params, trusted proxies, per-boot HMAC key under P1-A — never in gen_server state).
4. **GCRA** (token bucket as one integer, theoretical arrival time), atomic in one `update_counter`: `[{2, -1, Now, Now-1}, {2, I+1}]` with default `{K, Now}` → `Tat := max(Tat, Now) + I`. Allow iff `Tat − Now =< Capacity × I`. On deny undo with `update_counter(K, {2, -I}, {K, Now})` (exact: no clamp can interleave since Tat > Now + C·I), bump `{stat, Kind}`, return `{limited, ceil_s(Tat − Now − C·I)}`, `ceil_s(Ms) = max(1, (Ms+999) div 1000)`. Pure `geo_rate:gcra/3` mirrors it for tests.
5. **Limits** (app env, defaults in `.app.src`, validated by `geo_config:rate/0`; never `.env`): **locate per user: capacity 10, 1 token / 5 s** (dwell ≤ 1/10 s; 503 retries 5/10/20/30 s; ADR-020 recovery +1 per refused join; manual clicks, "Use my real location", reloads 1 each; burst absorbs reload/click storms; 429 `retry-after` ≤ 5 s → client retries via `unavailable`). **renew per IP: capacity 20, 1 / 6 s.** **session per IP**: R1. Separate buckets per endpoint.
6. **Check placement**: locate: 405 → 401 → query 400 → **locate bucket** (before the body: malformed bodies cost a token, 401s never) → body 415/413/400 → `guarded`: `cell_for` → **jump pre-check** (lock-free read; rejects before Mongo/MongooseIM — no `rooms` doc, no admin call for a spoofed far cell) → `touch_room` → `assign(Ctx#{move => Geohash})`; inside `assign` after `acquire`: **authoritative jump check** under the lock → grant → `geo_rate:accept_move/2` (right after grant `ok`, before settle) → settle/revoke. Session/renew: 405 → **IP bucket** → body (a 429 never reads the body). Buckets are lock-free before the lock, so rejected requests never take a waiter slot or wait on the 8 s deadline.
7. **Jump math** (pure `geo_move`): `Allowance = (diag(P_prev) + diag(P_new)) / 2` (equator diagonal = latitude-independent upper bound; 215.95 m for p7–p7). `Excess = max(0, haversine(centre(prev), centre(new)) − Allowance)` (haversine: equirectangular is wrong at 1 000 km). **ok** when no previous accept, or `Dt >= ResetAfterMs`, or `Excess × 1000 =< MaxSpeed × Dt`; negative Dt → 0; invalid previous geohash fails open. Else **reject** with `WaitMs = max(1, min(ResetAfterMs − Dt, ceil(Excess × 1000 / MaxSpeed) − Dt))`. Same and adjacent cells always pass at Dt = 0 (A↔B 81.7 m; diagonal neighbour 173 m; 2 cells east 163 m).
8. **State rules**: write only after a successful grant (rejected/503/500 never write); a same-cell accept refreshes the time; the reconciler's `adopt/2` writes nothing; empty state (new identity, restart) fails open. The first locate of an identity is always free (documented; bounded by the per-IP sign-up limit).
9. **Bounds**: sweep every 60 s in `handle_info`: `select_delete` bucket rows with `Tat =< Now` (full bucket = no row); `select_delete` move rows with `AcceptedMs < Now − ResetAfterMs`. Lifetimes: locate bucket ≤ 50 s + 60 s; session ≤ 600 s + 60 s; renew ≤ 120 s + 60 s; **a user's last cell ≤ reset + 60 s (61 min)**. Hard cap `rate_max_rows` (default 100 000): a request whose key is absent while `ets:info(size) >= cap` **fails open** (allowed, untracked); the sweep logs `rate_table_full` once per sweep while capped.
10. **Fail open on any internal error**: every public `geo_rate` function is total (`try … catch _:_ -> ok`): missing table during restart, missing `'$cfg'`, odd peers. The request path never logs. Owner callbacks guarded to exit with the bare atom `rate_failed`.
11. **Client IP** (pure `geo_client_ip`): peer not in `trusted_proxies` → client = peer, XFF ignored. Else split XFF on `,`, trim, walk from the right over ≤ 32 entries, skip trusted; first valid untrusted entry = client. An unparsable entry stops the walk → client = last trusted hop seen. All trusted (or no XFF) → the left-most entry examined (peer if no XFF). Parse with `inet:parse_strict_address/1` (no ports, no brackets); IPv4-mapped IPv6 → IPv4. Bucket key: IPv4 → `<<4, A, B, C, D>>`; IPv6 → `<<6, First64:64>>` (/64); bad peer → `<<"unknown">>`. No RFC 7239 `Forwarded`.
12. **`GEO_TRUSTED_PROXIES`**: comma-separated IPs/CIDRs, v4/v6, ≤ 32; host bits masked; prefix 0 rejected; prefix > 32/128 rejected; empty (default) = ignore XFF; read via `geo_config` (key `trusted_proxies`); bad value → `{bad_config, trusted_proxies}`. Dev: keep empty (Vite sends no XFF; all clients appear as the gateway). Phase 6: the reverse proxy's address only (fixed `ipv4_address` for Caddy or a pinned subnet); empty behind Caddy = everyone in one bucket (fails safe, but a gotcha).
13. **Responses** (`geo_http_reply`, `cache-control: no-store`): **429** `{"error":"rate_limited","message":"Too many requests. Try again later."}` + `retry-after`; **409** `{"error":"implausible_move","message":"This location is too far from your last one. Try again later."}` + `retry-after` (≤ reset/1000). 409 not 429 (client must distinguish; not a rate problem); not 403/422 (conflicts with server-side state).
14. **Logging**: request path logs nothing. Owner: `rate_summary` at notice once per sweep only if any counter > 0 (integers `locate, session, renew, jump, rows`; counters read then decremented by the read amount); `rate_table_full` at warning with `rows`. Never a key, IP, sub, geohash or room.
15. **`format_status/1`**: state → `#{rows => N}`; `message`/`reason` → `redacted`; `log` → `[]` (ADR-021 D6 pattern).
16. **Client**: locate 429 → `unavailable` with `retryAfterMs`; 409 code `implausible_move` → new failure `implausible-move` with `retryAfterMs`; other 409 → `bad-response`. Assigner: new `AssignFailure` `'implausible-move'`, automatic retry after `max(5 000, retryAfterMs ?? 60 000)` ms (≤ 300 s by the http clamp), `attempt` not incremented, no retry on the online event, a new cell cancels it, `retry()` still works. AreaPanel: C1 text, no button. Sign-up 429 → new `OnboardError` `'busy'`. Renew unchanged (test only). Under J1-A `failed.room` stays null.
17. **Existing CT suites**: `init_per_suite` sets `rate_locate`/`rate_session`/`rate_renew` = `{1000000, 1}`, `trusted_proxies` = `""`; cases where one identity jumps far use `new_sub()` per case (expected: `edges`; any 409 there is reuse). **No "disable jump check" switch.**

## Decisions for the user (recommended first)
- **R1 Sign-ups per client IP** (every attempt counts) — A: burst 10, then 1/min. B: burst 5, then 1/5 min. C: burst 20, then 1/30 s.
- **J1 Client on a rejected move (409)** — A: leave the old room (like every failure), show "too far", retry automatically at `retry-after` (≤ 5 min); server membership unchanged until the next accepted locate. B: keep the old room until a retry succeeds.
- **J2 Speed limit / reset** — A: 360 km/h (100 m/s), skip checks when the last accept is ≥ 1 h old. B: 300 km/h, 1 h. C: 360 km/h, 30 min.
- **J3 Dev** — A: always on (far preset jumps get 409; use a fresh `?identity=` to teleport; changes ADR-021 U3-A for far-apart second tabs). B: app-env switch to disable.
- **P1 Rate keys in memory** — A: pseudonymise with HMAC-SHA256 (truncated 16 bytes) under a per-boot random key kept only in the table. B: raw IP-derived keys and JIDs.
- **C1 Copy** — area panel on 409: "Nearby can't move you to this area yet. It's too far from your last area for the time that has passed. We'll try again automatically." (no button); Welcome on 429: "Too many new names were created from your network. Try again in a minute."; locate 429 reuses "Nearby can't reach your area chat right now. We'll keep trying."

## Steps (R1-A, J1-A, J2-A, J3-A, P1-A, C1)
1. **`geo_move.erl`** (new, pure, no logging, atom errors): `distance_m/2` (haversine, R = 6 371 008.8 m); `diagonal_m/1` for precisions 1..12 (lng bits `ceil(5p/2)`, lat bits `floor(5p/2)`, width/height = 360/2^lngbits and 180/2^latbits × R·π/180, `hypot`); `verdict/4` per Decision 7 via `geohash:centre/1`, total for any binary (invalid previous or new geohash → `ok`). Header: ADR-026, "inputs are cell identities; returns no coordinate".
2. **`geo_client_ip.erl`** (new, pure): `resolve/3`, `bucket_key/1`, `parse_cidrs/1`, `in_any/2` per Decisions 11–12; CIDR matching on integers; no crash on family mismatch.
3. **`geo_rate.erl`** (new gen_server): `init/1` creates the table, inserts `'$cfg'` (Cfg + `hmac_key => crypto:strong_rand_bytes(32)`), arms `erlang:send_after(SweepMs, self(), sweep)`, state `#{sweep_ms, timer}`. Public API (total, no logging): `take_user/2`, `take_ip/3`, `check_move/2`, `accept_move/2`; pure `gcra/3`, `pseudonym/2`. `take_*`: read `'$cfg'`; `PKey = crypto:macN(hmac, sha256, HmacKey, Tagged, 16)` with `Tagged = <<"u:", Jid/binary>>` or `<<"ip:", BucketKey/binary>>`; cap check `ets:member(T, K) orelse ets:info(T, size) < MaxRows` else allow; GCRA per Decision 4. `check_move`: look up `{move, PKey}`, `geo_move:verdict/4` with `erlang:monotonic_time(millisecond)`; reject bumps `{stat, jump}` → `{error, {implausible_move, ceil_s(WaitMs)}}`. `accept_move`: cap check, `ets:insert(T, {{move, PKey}, Geohash, Now})`. `handle_info(sweep)`: deletes (D9), stats read/decrement, logs (D14), re-arm. Callbacks guarded → `exit(rate_failed)`. `format_status/1` (D15). Header: ETS ownership, fail open, privacy, "never log a key".
4. **`geo_config.erl`**: `rate/0` validates `trusted_proxies` (string/binary via `parse_trusted_proxies/1`; `""`/unset → `[]`); `rate_locate`/`rate_session`/`rate_renew` each `{Capacity 1..1 000 000, IntervalMs 1..86 400 000}`; `jump_max_speed_mps` 1..100 000; `jump_reset_after_ms` 60 000..86 400 000; `rate_sweep_interval_ms` 1 000..3 600 000; `rate_max_rows` 1 000..10 000 000. Errors `{bad_config, Key}` (key only). Types `rate_cfg()`, `rate_key()`.
5. **`geo_service.app.src`**: `geo_rate` in `registered`; env defaults `{rate_locate, {10, 5000}}, {rate_session, {10, 60000}}, {rate_renew, {20, 6000}}, {jump_max_speed_mps, 100}, {jump_reset_after_ms, 3600000}, {rate_sweep_interval_ms, 60000}, {rate_max_rows, 100000}`.
6. **Config**: `sys.config.src` `{trusted_proxies, "${GEO_TRUSTED_PROXIES}"}`; `shell.config` `{trusted_proxies, ""}`; compose geo_service `GEO_TRUSTED_PROXIES: ${GEO_TRUSTED_PROXIES:-}`; `.env.example` `GEO_TRUSTED_PROXIES=` + comment (comma-separated IPs/CIDRs of the reverse proxy that sets X-Forwarded-For; empty = ignore XFF; dev: Vite sends none and geo_service sees the Docker gateway for every client; never `0.0.0.0/0`; Phase 6 = the proxy's address only).
7. **`geo_service_app.erl`, `geo_service_sup.erl`**: `{ok, Rate} ?= geo_config:rate()` → `rate => Rate`; `geo_rate` child after `geo_mongo_sup`, before `geo_membership` (`permanent`, shutdown 5000, worker); fix the stale comment ("rate limiter, room supervisor, registry arrive later") → ADR-025.
8. **`geo_room_access.erl`**: `ctx()` optional `move => geohash:geohash()`; in `assign_locked` before `grant`: if `move`, `geo_rate:check_move(UserJid, Geohash)`; reject → `{error, {implausible_move, S}}` with no grant/settle/revoke. After grant `ok`: `ok = geo_rate:accept_move(UserJid, Geohash)` (when `move`), before the settle try block. Update the `assign/3` spec; fully qualified calls.
9. **`geo_http_locate.erl`**: after `query_check`, `geo_rate:take_user(locate, user_jid(Sub, Cfg))` → `{limited, S}` 429; in `guarded`, after `cell_for`, the `check_move` pre-check → 409; pass `access_ctx(Cfg)#{move => Geohash}`; map `{error, {implausible_move, S}}` from `assign` → 409. Module comment: order + ADR-026.
10. **`geo_http_session.erl`, `geo_http_session_renew.erl`**: after the method check, `geo_rate:take_ip(session | renew, cowboy_req:peer(Req0), cowboy_req:header(<<"x-forwarded-for">>, Req0, undefined))` → `{limited, S}` 429 without reading the body. Module comments.
11. **`geo_http_reply.erl`**: `rate_limited(Seconds, Req)`, `implausible_move(Seconds, Req)` setting `retry-after` = `integer_to_binary(S)`.
12. **Web `api/locate.ts`**: `LocateFailure` gains `{ kind: 'implausible-move'; retryAfterMs: number | null }`; `failureFor`: 429 → unavailable (+ `retryAfterMs`); 409 with `code === 'implausible_move'` → implausible-move. Header.
13. **Web `geo/roomAssigner.ts`**: `AssignFailure` gains `'implausible-move'`, handled per D16 with `IMPLAUSIBLE_MIN_RETRY_MS = 5_000`, `IMPLAUSIBLE_DEFAULT_RETRY_MS = 60_000`; the timer checks generation and disposal like the unavailable timer.
14. **Web UI**: `AreaPanel.tsx` `describeFailure('implausible-move')` → `AREA_TEXT.locateTooFar`, action null; `ui/text.ts` `AREA_TEXT.locateTooFar`, `IDENTITY_TEXT.errorBusy` (C1), `ONBOARD_ERRORS.busy`; `state/identity.ts` `OnboardError` + `'busy'`; `state/identityController.ts` `mapCreateError` 429 → `'busy'`.
15. **Docs (coder)**: **ADR-025** "Room lifecycle without per-cell processes (P4-1-A)" (context, decision, rejected options, tree — from `phase-4-breakdown.md`). **ADR-026** "geo_rate: rate limits, impossible-jump check and client IP" (Context; Decisions (user); Decisions 1–17; Verified facts 1–14; Privacy; Residuals; Consequences; empty `### Live evidence (4b)`). Status lines: ADR-005 (jump detection landed; last cell ≤ reset + one sweep); ADR-017 D6 (session limit landed; `max_users_per_domain` still Phase 6); ADR-018 (429 after the query check; 409 after validation); ADR-019 (renew rate-limited); ADR-021 U3-A (far-apart second tab gets 409); ADR-023 (spoofing mitigated, not closed); ADR-024 (4a→4b deploy residual closed). ARCHITECTURE: supervision tree (remove `geo_room_sup`/`geo_room`/`geo_room_registry`; add `geo_rate`; note `geo_room_janitor` in 4d-1), modules table (`geo_rate`, `geo_move`, `geo_client_ip`), Locate & join step 3, HTTP table (429 on three endpoints, 409 on locate), "Status (Phase 4b)", Security "Rate limits". PROJECT.md: line 69 speed → the chosen value; resume line "supervised process-per-room lifecycle" → "supervised room lifecycle: idle retirement, membership expiry, rate limiting". ROADMAP left to the orchestrator.

## Interfaces
```erlang
%% geo_move (pure)
-type params() :: #{max_speed_mps := pos_integer(), reset_after_ms := pos_integer()}.
-spec verdict(Prev :: none | {geohash:geohash(), integer()}, New :: geohash:geohash(),
              NowMs :: integer(), params()) -> ok | {reject, WaitMs :: pos_integer()}.
-spec distance_m({number(), number()}, {number(), number()}) -> float().
-spec diagonal_m(geohash:precision()) -> float().
%% geo_client_ip (pure, total)
-type cidr() :: {inet:ip_address(), 0..128}.
-spec resolve(Peer :: term(), Xff :: binary() | undefined, [cidr()]) -> inet:ip_address() | unknown.
-spec bucket_key(inet:ip_address() | unknown) -> binary().  % <<4,A,B,C,D>> | <<6,P:64>> | <<"unknown">>
-spec parse_cidrs(term()) -> {ok, [cidr()]} | error.
-spec in_any(inet:ip_address(), [cidr()]) -> boolean().
%% geo_rate
-type kind() :: locate | session | renew.
-type bucket() :: #{capacity := pos_integer(), interval_ms := pos_integer()}.
-type cfg() :: #{buckets := #{kind() => bucket()}, max_speed_mps := pos_integer(),
                 reset_after_ms := pos_integer(), sweep_interval_ms := pos_integer(),
                 max_rows := pos_integer(), trusted_proxies := [geo_client_ip:cidr()]}.
-spec start_link(cfg()) -> gen_server:start_ret().
-spec take_user(locate, UserJid :: binary()) -> ok | {limited, RetryAfterS :: pos_integer()}.
-spec take_ip(session | renew, Peer :: term(), Xff :: binary() | undefined) -> ok | {limited, RetryAfterS :: pos_integer()}.
-spec check_move(UserJid :: binary(), geohash:geohash()) -> ok | {error, {implausible_move, RetryAfterS :: pos_integer()}}.
-spec accept_move(UserJid :: binary(), geohash:geohash()) -> ok.
-spec gcra(Tat :: integer(), NowMs :: integer(), bucket()) -> {allow, NewTat :: integer()} | {deny, WaitMs :: pos_integer()}.
-spec format_status(map()) -> map().
%% geo_config
-spec rate() -> {ok, geo_rate:cfg()} | {error, {bad_config, rate_key()}}.
-type rate_key() :: trusted_proxies | rate_locate | rate_session | rate_renew
                  | jump_max_speed_mps | jump_reset_after_ms | rate_sweep_interval_ms | rate_max_rows.
%% geo_room_access: ctx() gains optional move => geohash:geohash()
-spec assign(ctx(), RoomJid :: binary(), UserJid :: binary()) ->
    ok | {error, unavailable | failed | {implausible_move, pos_integer()}}.
```
HTTP (`cache-control: no-store`): 429 on `/api/locate`, `/api/session`, `/api/session/renew` `{"error":"rate_limited","message":"Too many requests. Try again later."}` + `retry-after: <1..>`; 409 on `/api/locate` `{"error":"implausible_move","message":"This location is too far from your last one. Try again later."}` + `retry-after: <1..3600>`; 200 unchanged.
```ts
export type LocateFailure = ... | { kind: 'implausible-move'; retryAfterMs: number | null };
export type AssignFailure = 'unavailable' | 'offline' | 'identity-invalid' | 'bad-response' | 'implausible-move';
export type OnboardError = 'empty' | 'invalid' | 'taken' | 'unavailable' | 'failed' | 'busy';
```

## Tests required
- `geo_move_tests` (EUnit + PropEr): oracles `distance_m(A,B)` 81.71 ± 0.05; `distance_m(A,C)` 960 978 ± 50; `diagonal_m(7)` 215.95 ± 0.01; `diagonal_m(6)` 1 365.82 ± 0.01; `diagonal_m(5)` 6 910.55 ± 0.01. Verdicts (100 m/s, 1 h): none → ok; A→B Dt 0 → ok; A→4 cells east (`geohash:neighbour` ×4, ≈ 326.85 m, excess ≈ 110.9 m) reject at Dt 1 000, ok at Dt 1 200; A→C Dt 5 000 → `{reject, 3 595 000}`, Dt 3 600 000 → ok; antimeridian (0, 179.9995)/(0, −179.9995) ok at Dt 0; pole (89.999, 0)/(89.999, 180) ok at Dt 1 000; p7→p5 uses `(215.95 + 6 910.55)/2`; negative Dt → 0; invalid previous → ok. Properties: symmetry; monotonic in Dt; ok at `Now + WaitMs`; total over random valid geohashes p5..7.
- `geo_client_ip_tests` (trusted `10.0.0.0/8`): untrusted peer `203.0.113.7` + XFF `1.2.3.4` → peer; trusted peer no XFF → peer; `198.51.100.9` → it; `6.6.6.6, 198.51.100.9` → `198.51.100.9`; `198.51.100.9, 10.0.0.3` → `198.51.100.9`; `garbage, 198.51.100.9` → `198.51.100.9`; `198.51.100.9, garbage` → `10.0.0.2` (peer); `10.0.0.3, 10.0.0.4` → `10.0.0.3`; trusted `[]` → peer; 40 entries → right-most 32 only; `198.51.100.9:443` → invalid; `::ffff:198.51.100.9` → `{198,51,100,9}`. `bucket_key`: same /64 → same key; different /64 → different; v4 vs mapped v6 same; bad peer `<<"unknown">>`. `parse_cidrs`: `""` → `[]`; mixed list; host bits masked; prefix 0, 33/129, junk, 33 entries → `error`. PropEr: `resolve/3` total.
- `geo_rate_tests` (owner started): `gcra/3` C allowed at one instant, (C+1)-th denied with `WaitMs = I`, spaced always allowed, negative `Now` works; PropEr ETS `take` sequence = pure `gcra`; 50 processes on one key capacity 10 → exactly 10 `ok`; sweep deletes expired, keeps live; cap → new key allowed + not inserted, `rate_table_full` once per sweep; owner stopped → all ok; `rate_summary` counts, nothing when zero; `sys:get_status` + forced crash contain no JID/IP/geohash; table rows contain no raw JID/IP.
- `geo_config_tests`: each rate key default/valid/invalid → `{bad_config, Key}` key only; `trusted_proxies` unset/empty → `[]`.
- `geo_room_access_tests` (meck): `move` + reject → no `geo_xmpp_admin` call, no settle, `{error, {implausible_move, S}}`; accept → `accept_move` exactly once after grant ok, before settle; grant fails → no `accept_move`; no `move` → no `geo_rate` call.
- Child order: `geo_mongo_sup, geo_rate, geo_membership, geo_reconcile, geo_http`.
- CT `geo_locate_SUITE` group `rate` (locate `{3, 1000}`, speed 100, reset 60 000): 4 rapid → 3 × 200 then 429 `retry-after` 1, body `rate_limited`, 200 after 1 s; 401 costs no token, 400 body does; A → C → 409 `implausible_move` `retry-after` ≈ 60, fake MIM no call for C, Mongo `rooms` count unchanged; A → B 200; A then ~2.2 km north → 409 `retry-after` ≈ 20, then 200; restart `geo_rate` child → A → C 200 (fail open); captured logs + `sys:get_status` no sub/cell/room/`r_`. Existing groups generous limits; `edges` fresh subs.
- CT `geo_session_SUITE` group `rate`: session `{3, 60000}`: 4 invalid-nickname requests → 3 × 400, then 429 `retry-after` ≈ 60; 429 even with a 2 KB body; renew own bucket; `trusted_proxies` `""` → different XFF share one bucket; `"127.0.0.1/32"` → XFF `198.51.100.1`/`.2` separate, `6.6.6.6, 198.51.100.1` counts against `.1`; logs no `198.51.100.`.
- Web: `locate.test.ts` 429 + `retry-after: 3` → `{unavailable, 3000}`; 409 `implausible_move` + `retry-after: 120` → `{implausible-move, 120000}`; 409 `conflict` → bad-response; 409 without `retry-after` → null. `roomAssigner.test.ts` (fake timers): implausible → failed room null; retry after max(5 s, retry-after); default 60 s; 900 s (clamped to 300 s upstream) → 300 s; no online retry; new cell cancels; `retry()` immediate; `attempt` unaffected. `AreaPanel.test.tsx` text, no button, `role="status"`. `identityController.test.ts` 429 → busy. `tokenManager.test.ts` renew 429 `retry-after: 20` → retrying, ≥ 20 s, success → valid. `chatFlow.test.tsx` fix A → join; C after dwell → 409 → old room left, too-far text, no button, one locate until the retry timer. `text.test.ts`.

## Acceptance criteria
- AC1 eunit, ct (mongo up), dialyzer (0), fmt --check; npm typecheck, lint, test.
- AC2 `-spec` on new exports; `geo_move`, `geo_client_ip` pure; only `geo_rate.erl` writes the `geo_rate` table.
- AC3 locate order 405 → 401 → query 400 → 429 → 415/413/400 → validation → 409 pre-check → Mongo → lock → 409 authoritative → grant → `accept_move` → settle/revoke; session/renew 405 → 429 → body.
- AC4 rejected jump: no Mongo write, no admin call; rejected/503/500 write no move row.
- AC5 lifetimes: buckets swept when full; move rows by reset + one sweep; cap → fail open; no table → fail open.
- AC6 privacy: no log, `sys:get_status`, exit reason or HTTP body holds an IP, sub, geohash or room; no table row holds a raw IP or JID (P1-A).
- AC7 `GEO_TRUSTED_PROXIES` in `.env.example`, compose, `sys.config.src`, `shell.config`; bad value stops the app with `{bad_config, trusted_proxies}`, no value printed.
- AC8 client: 429 → unavailable retry; 409 → implausible-move text, auto retry, no button, room left; sign-up 429 → `errorBusy`; renew 429 → retrying; bundle ≤ 281 427 B.
- AC9 [LIVE] setup: rebuilt image, four healthy, `npm run dev`, `GEO_TRUSTED_PROXIES` empty; tokens/credentials in scratchpad files, never printed.
- AC10 [LIVE] one fresh identity, 12 rapid locates of A → 10 × 200, then 429 `retry-after` 1..5, body `rate_limited`; after `retry-after` → 200.
- AC11 [LIVE] same identity A then C within seconds → 409 `implausible_move`, `retry-after` ≈ 3 595 ± 10; Mongo `rooms` count unchanged; A's affiliations still list the user, no C room. Browser tab at A picks C: after the dwell, one locate 409, too-far text, room left, no "Find my area chat"; picking A again → one locate 200 after the dwell, rejoined; ≤ 1 automatic locate in the following 2 min.
- AC12 [LIVE] A → B immediately 200; A then ~2.2 km north (57.6687, 10.4075) ~3 s later → 409 `retry-after` ≈ 17–18 (±2 s vs the formula with actual centres); after `retry-after` → 200.
- AC13 [LIVE] 11 × `POST /api/session` nickname `a` via `http://localhost:5173/api/session` → 10 × 400, then 429 `retry-after` ≤ 60; Welcome page shows "Too many new names…"; after `retry-after` → 400 again; renew: 21 bad-shape → 20 × 400, then 429. Run last or wait out the refill (dev clients share the gateway IP).
- AC14 [LIVE] default empty list: drained with `X-Forwarded-For: 198.51.100.1`, a request with `198.51.100.2` still 429. Optional: start geo_service with `GEO_TRUSTED_PROXIES=<gateway>` in the shell env (not `.env`): separate XFF → separate buckets; `6.6.6.6, 198.51.100.1` counts against `.1`; revert.
- AC15 [LIVE] identity at A, `docker compose restart geo_service`, A → C → 200 (fail open); RestartCount 0 before the deliberate restart.
- AC16 [LIVE] logs: 0 hits for `198.51.100.`, `6.6.6.6`, test subs outside `session_created`, A/B/C centre digits, `u4pruy`, `gcpvj0`, `REDACTED:room`, `eyJ`, `xp1_`; `rate_summary` integers only; `sys:get_status(geo_rate)` via `eval` counts only.
- AC17 [LIVE] cleanup: identities + profiles removed; test rooms loaded via the owner and deleted; Mongo room docs deleted; `muc_room_aff` = 3 lobby rows; browser storage cleared.
- Not checkable live: real flights / high-speed travel (unit-tested); IPv6 clients (listener IPv4; IPv6 unit-tested via XFF).

## Risks / watch-outs
- Monotonic time is negative: never 0 as "no TAT"; default object `{K, Now}`.
- XFF trust: a wrong `GEO_TRUSTED_PROXIES` lets anyone spoof XFF or puts everyone in one bucket; only the right-most untrusted hop is used; Phase 6 must set the proxy address.
- NAT/CGNAT/shared Wi-Fi share a bucket (R1); an IPv6 /48 holder has 65 536 /64 buckets.
- Sybil: the first locate of an identity is free; real mitigation is R1 + Phase 6 `max_users_per_domain`.
- Fail-open restarts reset buckets and jump state (geo_rate takes no external input, so it can't be crashed remotely).
- Public ETS is writable by any local process; only `geo_rate` writes it (review).
- Existing CT churn: generous limits + fresh subs; never weaken assertions.
- Dev: preset teleports get 409 (J3-A); live tests use fresh identities for far jumps.
- The two jump checks (lock-free pre-check, authoritative under the lock) use the same `check_move`; don't remove the one under the lock.
- Cowboy may close the connection after a 429 without reading the body (harmless, as today's 413/415).
- A coarse/IP fix after a reload can be rejected; the client self-heals on the next good commit (≥ 10 s).
- The client retries 409 at most every 5 min (http clamp).

## Out of scope
Per-IP limit on `/api/locate`; CAPTCHA; MongooseIM `max_users_per_domain` and traffic shaping (Phase 6); persisting rate state; RFC 7239 `Forwarded`; Caddy/nginx config; membership expiry/heartbeat (4c); janitor and room-keyed lock (4d-1); MAM purge (4d-2); account cleanup; changing ADR-024 hysteresis; the 200 body; env toggles to disable checks; new redaction patterns.

## Proposed CLAUDE.md changes (user-owned; list only)
- Privacy: "geo_rate holds each user's last accepted cell for at most `jump_reset_after_ms` + one sweep, and client-IP-derived bucket keys for minutes. Never log either, never lengthen their lifetime, and keep the keys pseudonymised (ADR-026)."
- Erlang/OTP: "Rate checks run in the request process against `geo_rate`'s public ETS table, are total and fail open; never route them through a gen_server call. Only `geo_rate.erl` writes that table."
- Erlang/OTP: "Every new public HTTP endpoint gets a `geo_rate` bucket: per user if authenticated, per client IP (`geo_client_ip`) otherwise."
- General: "`GEO_TRUSTED_PROXIES` lists only the reverse proxy that sets X-Forwarded-For; keep it empty in dev; never `0.0.0.0/0`."
- From 4a, if not added yet: "geo_service has no per-room processes (ADR-025); room lifecycle work lives in single supervised workers."
- Still pending from 3g: remove the `rooms.center` 2dsphere mention.
