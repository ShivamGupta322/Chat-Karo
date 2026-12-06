# Plan: Slice 4a — client hysteresis, automatic room switching, "You entered …"

Status: PLANNED by supervisor 2026-12-06 (HEAD 020680c). New **ADR-024**; amends ADR-013 §3 (superseded) and fills ADR-019 D3 ("hysteresis runs in the browser"). **Web only**: no geo_service, infra or MongooseIM change. Phase context: `phase-4-breakdown.md`.

**User decisions (2026-12-06):** H1-A (margin `max(25 m, min(accuracy, 100 m))`), H2-A (10 s dwell, restarting on a candidate change), H3-A (coarse fixes > 1000 m never auto-switch; keep the prompt). H4-A (dev picks use the same hysteresis with accuracy 0), N1-A (notice in the AreaPanel status line for 10 s) and N2-A ("Moving into Area X…" during the dwell) taken as recommended.

## Goal
Later device fixes switch the room automatically, but only once the device is clearly outside its current cell — a margin beyond the cell edge that grows with the fix's accuracy, held for a dwell time — so edge jitter never causes join/leave flapping. During the dwell the user sees "Moving into Area X…"; after the switch "You entered Area X.". Dev-pin picks use the same path, so the phase demo ("drag the dev pin across cells and watch rooms switch") runs the real code. No raw coordinate or accuracy value leaves the `watchPosition` callback.

## Context
- Roadmap Phase 4 item 2; depends only on 3e-3 (assigner) and 3f-2 (321 move flow), both done. ADRs: 013 §3 (current "prompt only", superseded), 019 D3 (cell centre only; hysteresis in the browser on the raw fix), 021 D7 (321 = moving), 014 (dev map shades the whole cell, never the point), 009 (copy in `ui/text.ts`).
- Touched: `web/src/geo/{useLocation.ts,useArea.ts,index.ts,devLocationText.ts}`, new `web/src/geo/hysteresis.ts` and `web/src/geo/useEnteredNotice.ts`, `web/src/components/AreaPanel.tsx`, `web/src/pages/Chat.tsx`, `web/src/ui/text.ts`. Tests: `web/tests/geo/{useLocation,useArea}.test.tsx`, `web/tests/components/AreaPanel.test.tsx`, `web/tests/integration/chatFlow.test.tsx`, `web/tests/ui/text.test.ts`, `web/tests/helpers/fakeGeolocation.ts`; new `web/tests/geo/hysteresis.test.ts`, `web/tests/geo/useEnteredNotice.test.tsx`.
- Unchanged: `geo/roomAssigner.ts`, `api/*`, `state/*`, `xmpp/*`, all geo_service and infra. **No new dependency.**

## Verified facts
1. `useLocation` turns each fix into a Cell in the success callback; the reducer's `fix` case returns the same state when the geohash is unchanged (`useLocation.ts:62-64`, `:129-141`) — once a fix carries more than the geohash, the dedupe must compare the extra fields.
2. `useArea` commits the first fix and afterwards only raises `moved`, with `commitMove` as the manual switch (`useArea.ts:39-55`, `:73`); dev picks set `devCell` at once (`:49-54`). `AreaPanel` shows `moved` with "Switch to my new area" (`AreaPanel.tsx:67-69`).
3. The assigner aborts the in-flight request on a new geohash and keeps the previous room while the new request runs; the same geohash does nothing (`roomAssigner.ts` `assign()`). One commit = exactly one locate; no network code changes.
4. The server revokes the old room after the new grant; the 321 shows as "Moving you to your new area's chat…" while assigning (`pages/Chat.tsx` `moving`; ADR-021 D7; live 3f-2 AC8).
5. Geometry: a p7 cell is 18 lng bits × 17 lat bits → both sides 0.001373291°; at 57.65°N ≈ 82 m wide × 152 m tall; above ~80°N < 27 m wide. Test spot B (57.64911, 10.4087) is **≈ 31.4 m** east of u4pruyd's east edge (edge 10.408172607421875 = centre 10.407485961914062 + half-width 0.000686645507812; 0.000527393° × 111 194.93 m/° × cos 57.64911° ≈ 31.38 m). Spot A (57.64911, 10.40744) is inside u4pruyd (`geo/devPresets.ts`).
6. W3C Geolocation: `coords.accuracy` in metres (95% confidence), always present. `WATCH_OPTIONS` `enableHighAccuracy: false`, `maximumAge: 60 s` (`useLocation.ts:36-40`). Fixes arrive irregularly; desktop IP fixes can be kilometres off (ADR-013 §5).
7. The client validates `room_jid` by shape and labels use `room.cell` (ADR-023 D7); the notice can use `assignment.room.cell`.
8. Bundle baseline 275 032 B → ceiling **279 032 B** (ADR-023 Consequences).

## Decisions (supervisor)
1. **Trigger on leaving the committed cell, not entering the new one**: a switch is a candidate only when the fix is ≥ the required margin *outside the committed cell* (distance from point to the cell rectangle). "≥ margin inside a different cell" never settles when walking along the edge between two other cells (worse at high latitude). ARCHITECTURE "Moving" reworded.
2. **Pure geometry in `geo/hysteresis.ts`**: equirectangular distance, R = 6 371 008.8 m (111 194.93 m/°), < 0.5% error at these distances; longitude difference wrapped at ±180; `cos` of the nearest point's latitude (point latitude clamped to the cell's south/north); never NaN.
3. **Assessment inside the `watchPosition` callback**: point and accuracy stay locals; state carries only a `FixAssessment` (Cell + two booleans). `useLocation` gets the committed cell through a getter (a ref owned by `useArea`).
4. **Dwell is a timer, not a fix count** (fixes are irregular; the dev pin gives one "fix" per click): an effect keyed on the candidate geohash; cleanup = restart semantics; a fix with the same candidate keeps the timer.
5. **Immediate (no hysteresis)**: the first device fix, the first dev pick, and "Use my real location" (`dev.clear`). Location lost: unchanged (room left). Transient error after a fix keeps the last cell (unchanged).
6. **Locate path unchanged**: committed cell → `useRoomAssignment` → assigner → one locate per commit, cell centre only (ADR-019 D3).
7. **Notice from the assignment**: a new `assigned` whose `room.cell` differs from the previous `assigned`; names the room actually given, never a candidate; no notice on the first assignment after `none`.
8. **Constants are module constants** (not env): `MIN_MARGIN_M = 25`, `MAX_MARGIN_M = 100`, `COARSE_ACCURACY_M = 1000`, `DWELL_MS = 10_000`, `ENTERED_NOTICE_MS = 10_000`.
9. Under H3-A, `moved` and `commitMove` stay, for coarse fixes only.

## Decisions for the user (recommended first)
- **H1 Margin past the edge** — A: `max(25 m, min(accuracy, 100 m))`. B: fixed 25 m. C: fixed 50 m (breaks A→B dev flow: B is 31 m past).
- **H2 Dwell** — A: 10 s, restarting when the candidate changes (driving keeps the old room until you slow down; ≤ one automatic locate per 10 s). B: 10 s committing the latest candidate (driving switches every 10 s). C: 30 s.
- **H3 Coarse fixes (accuracy > 1000 m)** — A: never auto-switch; keep the "You seem to have moved / Switch to my new area" prompt for them only. B: treat like any fix. C: ignore, no prompt.
- **H4 Dev picks** — A: same hysteresis as a device fix with accuracy 0. B: immediate, as today.
- **N1 "You entered …" notice** — A: AreaPanel's existing `role="status"` line for 10 s. B: a timeline notice (needs a room-store action; `state/` can't import `geo/`). C: until the next move.
- **N2 Pending text during the dwell** — A: "Moving into Area X…". B: silent.

## Steps (H1-A, H2-A, H3-A, H4-A, N1-A, N2-A)
1. **`web/src/geo/hysteresis.ts`** (new, pure, no console): constants above, `requiredMarginM`, `distanceOutsideM`, `assessFix` (Interfaces). `beyond`: true when `committed === null`; false when the cell equals the committed cell; else `distanceOutsideM(point, committed) >= requiredMarginM(accuracy)`. `coarse`: `accuracy !== null && Number.isFinite(accuracy) && accuracy > COARSE_ACCURACY_M`. Header: ADR-024, "point and accuracy are never stored or returned".
2. **`web/src/geo/useLocation.ts`**: optional third param `getCommitted?: () => Cell | null`. In the success callback read `pos.coords.latitude`, `longitude`, `accuracy` into locals, call `assessFix(point, accuracy, getCommitted?.() ?? null, precision)`, dispatch `{type:'fix', fix}`; a failed assessment calls `fail(2)` as today. `watching` becomes `{status:'watching'; fix: FixAssessment}`. Reducer returns the same object only when geohash, `beyond` and `coarse` are all equal. `useLocation(7, deps)` still works.
3. **`web/src/geo/useArea.ts`**: keep `committed` (device) plus a `committedRef` updated during render; pass `() => shownCellRef.current` to `useLocation`. Device candidate: latest watching, `fix.cell !== committed`, `fix.beyond`, `!fix.coarse` → `fix.cell`, else null. `moved`: watching, `fix.coarse`, `fix.cell !== committed`. Dwell effect keyed on the active candidate's geohash: `setTimeout(DWELL_MS)` commits; cleanup clears. **Dev path**: `dev.set(point)` — inactive dev pin → commit immediately (as today); active → `assessFix(point, 0, devCell, 7)`: same cell → clear dev candidate; beyond → set dev candidate (Cell); within margin → clear. The same dwell effect commits `devCell`. The point is never kept; `DevOverride.cell` stays the committed dev cell (map shades the room's cell, ADR-014). `dev.clear()`: clear dev cell + candidate, commit the latest device cell immediately. Located state: `{status:'located', cell, source, pending: Cell | null, moved: boolean}`. `commitMove` stays, switches only when `moved`. Header comment.
4. **`web/src/geo/useEnteredNotice.ts`** (new): `useEnteredNotice(assignment, durationMs = ENTERED_NOTICE_MS): string | null` (geohash). Ref holds the last assigned cell; on `assigned` with `room.cell` ≠ previous non-null → set notice + timer to clear; on `none` → clear notice and ref; on `failed` → clear notice, keep ref; same-cell refresh → no notice; clean up the timer on unmount.
5. **`web/src/geo/index.ts`**: export `useEnteredNotice`, `type FixAssessment`; not the geometry functions.
6. **`web/src/ui/text.ts`**: `AREA_TEXT.movingInto(label)` = `Moving into ${label}…`; `AREA_TEXT.entered(label)` = `You entered ${label}.`; keep `moved`, `switchArea`.
7. **`web/src/components/AreaPanel.tsx`**: prop `entered: string | null`. `describe(located)` precedence: failed → failure text; assigning → assigning; `area.pending` → `movingInto(areaLabel(pending.geohash))`, no action; `entered` → `entered(areaLabel(entered))`, no action; `area.moved` → moved + switch; else empty. Focus handling unchanged.
8. **`web/src/pages/Chat.tsx`**: `const entered = useEnteredNotice(assignment);` → `AreaPanel`. `moving`/321 logic unchanged.
9. **`web/src/geo/devLocationText.ts`**: `DEV_MAP_TEXT.hint` → "Click the map to walk there. Nearby moves you once you're about 25 m into a new area for 10 seconds. The shaded square is your current area, not an exact spot. Keyboard users: …" (keep the rest). Rename `presetB` only if misleading. Dev-only, tree-shaken.
10. **Docs (coder)**: **ADR-024 "Client movement: hysteresis and automatic room switching"** — Context; Decisions (user); Decisions 1–9; Verified facts 1–8; Privacy; Residuals; Consequences (bundle); empty `### Live evidence (4a)`. ADR-013 status line (§3 superseded by ADR-024); ADR-019 D3 one line (hysteresis landed in ADR-024); ARCHITECTURE "Moving" (exit-margin rule, dwell, heartbeat deferred to 4c), `geo/` tree (`hysteresis.ts`, `useEnteredNotice.ts`, "hysteresis arrives in Phase 4" → "ADR-024"), state-flow line. ROADMAP left to the orchestrator.

## Interfaces
```ts
// geo/hysteresis.ts
export const MIN_MARGIN_M = 25;
export const MAX_MARGIN_M = 100;
export const COARSE_ACCURACY_M = 1000;
export const DWELL_MS = 10_000;
export const ENTERED_NOTICE_MS = 10_000;
export interface FixAssessment { readonly cell: Cell; readonly beyond: boolean; readonly coarse: boolean }
/** null, NaN, negative or infinite -> MAX_MARGIN_M; otherwise clamp(accuracy, MIN, MAX). */
export function requiredMarginM(accuracyM: number | null): number;
/** Metres from point to the cell rectangle; 0 inside or on the edge; lng wrapped at ±180; finite. */
export function distanceOutsideM(point: GeoPoint, cell: Cell): number;
export function assessFix(point: GeoPoint, accuracyM: number | null, committed: Cell | null, precision: CellPrecision):
  { ok: true; fix: FixAssessment } | { ok: false; error: GeohashError };
// geo/useLocation.ts
export type LocationState = ... | { status: 'watching'; fix: FixAssessment };
export type LocationEvent = ... | { type: 'fix'; fix: FixAssessment };
export function useLocation(precision: CellPrecision, deps?: LocationDeps, getCommitted?: () => Cell | null):
  { state: LocationState; start: () => void };
// geo/useArea.ts
export type AreaState =
  | { status: 'located'; cell: Cell; source: 'device' | 'dev-pin'; pending: Cell | null; moved: boolean }
  | { status: Exclude<LocationState['status'], 'watching'> };
// geo/useEnteredNotice.ts
export function useEnteredNotice(assignment: RoomAssignment, durationMs?: number): string | null;
// components/AreaPanel.tsx: AreaPanelProps gains `entered: string | null`.
```
No HTTP, Mongo or Erlang change; the locate body stays exactly `{"lat","lng"}` (cell centre).

## Tests required
- `hysteresis.test.ts`: `requiredMarginM` null/NaN/−1/Infinity → 100, 0 → 25, 60 → 60, 500 → 100. `distanceOutsideM`: inside u4pruyd → 0; on the east edge → 0; spot B → 31.38 m ± 0.5 (hand-computed oracle); north of the cell → Δlat × 111 194.93; beyond a corner → `hypot`; antimeridian: cell of (0, 179.9999), point (0, −179.9999) → 11.12 m ± 0.2 + mirror; pole row (89.9999, lng + 90°) finite < 50 m; never NaN (small property loop). `assessFix`: committed null → `beyond` true; same cell → false; 10 m past the edge → false; spot B accuracy 0 → true; spot B accuracy 60 → false; accuracy 2000 → `coarse` true; invalid latitude → error; result keys exactly `cell, beyond, coarse`.
- `useLocation.test.tsx`: fix carries an assessment; same cell with changed `beyond` → new state object; same flags → same object; `getCommitted` read inside the callback; `JSON.stringify(state)` never contains the emitted lat/lng. Extend `fakeGeolocation.emit(lat, lng, accuracy?)`.
- `useArea.test.tsx` (fake timers): first fix commits immediately; spot B → `pending` u4pruye, still u4pruyd at 9 999 ms, u4pruye at 10 000 ms with `pending` null; 10 m past → no pending after 30 s; back in A during the dwell → pending cleared, no commit; B then C at 5 s → C at 15 s, B never; B at 0 and B again at 5 s → commits at 10 s; coarse fix in B → `moved` true, no pending, `commitMove` switches; denied during the dwell → `denied`, no timer left; dev: first pick immediate, second pick at B → pending then commit after 10 s, pick 10 m past → nothing, `dev.clear()` → device cell immediately; after unmount `vi.getTimerCount() === 0`. Rewrite the old "fix in another cell only flags moved" case.
- `useEnteredNotice.test.tsx`: no notice on the first assignment; second assigned in a different cell → geohash, null after 10 s; same-cell re-assign → none; `none` → cleared and the next assignment shows none; `failed` → cleared; newer notice replaces the old one and its timer.
- `AreaPanel.test.tsx`: pending, entered, coarse prompt + button; precedence; all inside `role="status"`.
- `chatFlow.test.tsx` (fake transport, fake locate, fake timers): fix A → one locate + join A; fix B → 0 locates before 10 s, then exactly one locate with B's oracle centre; 321 for A → "Moving you…", join B, "You entered Area u4pruye."; locate bodies over the run exactly `[A centre, B centre]`. Update existing B flows to advance timers.
- `text.test.ts`: new strings. Lint tests unchanged and passing.

## Acceptance criteria
- AC1 typecheck, lint, test green; `git diff --stat` shows no `geo_service/`, `infra/`, `docker-compose.yml`.
- AC2 `geo/hysteresis.ts` pure (no console/storage/network); point and accuracy only as locals in the `watchPosition` callback, `dev.set`, and hysteresis arguments — never in state, store, prop, event or log (test + review).
- AC3 margin, dwell, restart, cancel, coarse and immediate cases as in the useArea tests.
- AC4 one commit = exactly one locate with the cell centre; request path unchanged.
- AC5 notice only after a change of assigned room, cleared after 10 s; pending text during the dwell.
- AC6 [LIVE] setup: four services healthy (stack currently stopped — start first); `npm run dev`; two fresh identities in two tabs at spot A, chatting.
- AC7 [LIVE] tab A picks spot B: "Moving into Area u4pruye…" at once, 0 `/api/locate` in the first 9 s; ~10 s later exactly one locate 200, 321 for the old room, join of the new room, "You entered Area u4pruye." for ~10 s; tab B sees "<nick> left"; no "Join again" in the recorded status texts.
- AC8 [LIVE] in u4pruyd pick ~10 m past the east edge (57.64911, 10.40834): after 30 s, 0 locates, no pending text.
- AC9 [LIVE] spot B then spot A within 5 s → 0 locates over 30 s; spot B then spot C within 5 s → exactly one locate, for C, ~10 s after the C click, none for B.
- AC10 [LIVE] privacy: locate bodies = cell-centre oracle strings only; 0 hits for raw spot values, the near-edge value, `accuracy`, `lat|lng|latitude|longitude` in WS frames and console; localStorage only identity keys.
- AC11 [LIVE] existing flows: "Use my real location" (or denied) as before; Mongo outage during a switch → unavailable, then automatic recovery (one run).
- AC12 [LIVE] production build ≤ 279 032 B (delta reported); 0 hits for `Test spot A|Test locations|leaflet`; 1 hit each for `Moving into` and `You entered`.
- AC13 [LIVE] cleanup: identities + profiles removed; test rooms loaded via the owner and deleted; Mongo room docs deleted; `muc_room_aff` = 3 lobby rows.
- Not checkable live: real-device walking and coarse fixes (unit-tested; caveat in ADR-024).

## Risks / watch-outs
- Stale-flag dedupe: deduping on geohash only means a deeper fix in the same candidate never sets `beyond` → no switch (tested).
- Ref staleness: `beyond` is against the committed cell at fix time; update the ref synchronously during render, not in a late effect.
- Timers: StrictMode double effects; clean up on every candidate change and unmount; background tabs throttle timers (late switches acceptable).
- Geometry: longitude wrap and pole rows tested; no haversine needed.
- More automatic locates without 4b: fine while localhost-only; 4b next; don't deploy publicly between 4a and 4b.
- Coarse fixes never auto-switch (H3-A): an IP-located desktop keeps its first room until "Switch".
- 4b's bucket and jump allowance must accept ≤ one automatic locate per 10 s plus 503 retries and ADR-020 recovery.
- 4c expiry must treat occupants as active or add a heartbeat; 4a deliberately has none.
- Fixture churn: tests assuming an instant B switch must advance timers — don't weaken assertions.
- Accuracy isn't a location but is never stored or logged.

## Out of scope
All server changes (`geo_rate`, jump check, expiry, janitor, MAM purge, `mod_ping` tuning); heartbeat locate; suspending switches at speed; "Switch now" during the dwell; timeline notice (N1-B); range slider/neighbours; `WATCH_OPTIONS`; roomAssigner/api/xmpp changes; ADR-013/014 dev-map rules; ROADMAP item 1 and the supervision tree (wait for P4-1 / ADR-025).

## Proposed CLAUDE.md changes (user-owned; list only)
- Frontend/Privacy: "Room switching is automatic (ADR-024). The hysteresis lives in `geo/hysteresis.ts`. A fix's coordinates and accuracy exist only inside the `watchPosition` callback or `dev.set` and are reduced to a `FixAssessment` (cell plus flags) at once."
- Frontend: "Never call `/api/locate` for a later fix that has not passed the margin and dwell. Only the first fix, the first dev pick and 'Use my real location' switch immediately."
- If P4-1-A: "geo_service has no per-room processes; MongooseIM's `mod_muc_room` is the per-room process. Room lifecycle work lives in single supervised workers (`geo_room_janitor`, `geo_membership` expiry, `geo_rate`)."
