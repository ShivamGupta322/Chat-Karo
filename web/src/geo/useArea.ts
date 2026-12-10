import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { RANGE_PRECISION, cellFor, widen, type AreaRange, type Cell, type CellPrecision, type GeoPoint } from './cell';
import type { GeohashError } from './geohash';
import { DWELL_MS, assessFix } from './hysteresis';
import { useLocation, type LocationState } from './useLocation';

export interface DevOverride {
  readonly active: boolean;
  /** The dev cell (no coordinates), or null. */
  readonly cell: Cell | null;
  /**
   * Validates via cellFor and, when the pin is already active, assesses the point against the current dev cell
   * (accuracy 0). Only Cells are stored. The point is not retained.
   */
  set(point: GeoPoint): { ok: true } | { ok: false; error: GeohashError };
  clear(): void;
}

export type AreaState =
  | {
      status: 'located';
      cell: Cell;
      source: 'device' | 'dev-pin';
      /** The area the user is moving into, while the dwell runs. */
      pending: Cell | null;
      /** A coarse fix is elsewhere: the user may switch by hand. */
      moved: boolean;
    }
  | { status: Exclude<LocationState['status'], 'watching'> };

export interface AreaController {
  state: AreaState;
  /** "Share my location" / "Try location again" */
  start: () => void;
  /** "Switch to my new area" (coarse fixes only) */
  commitMove: () => void;
  range: AreaRange;
  /** Switches at once, to the cell of the latest fix (or dev pick) at that range. */
  setRange: (range: AreaRange) => void;
  dev: DevOverride;
}

/** Fixes and dev picks are kept as block cells; the chosen range only widens them (ADR-030). */
const PRECISION: CellPrecision = 7;

/**
 * Combines the device location, an optional dev spot and the cell the user has settled in (ADR-024).
 * The room changes at once on the first device fix, the first dev pick, dev.clear and location loss. Later
 * fixes (device or dev pin) only switch after being clearly outside the current cell (margin) and staying the
 * candidate for DWELL_MS; coarse fixes never switch by themselves and raise `moved` for a manual switch.
 * Nothing here holds a coordinate or an accuracy: a fix is a FixAssessment, a dev pick is reduced in `set`.
 */
export function useArea(): AreaController {
  const [range, setRangeState] = useState<AreaRange>('block');
  // Block cells, whatever the range.
  const [devCell, setDevCell] = useState<Cell | null>(null);
  const [devCandidate, setDevCandidate] = useState<Cell | null>(null);
  // The device's settled cell at the current range.
  const [committed, setCommitted] = useState<Cell | null>(null);

  // The cell the room is for, read by useLocation inside each fix. Updated during render, so a fix that arrives
  // right after a commit is judged against the new cell, not the previous one.
  const shownCellRef = useRef<Cell | null>(null);
  const devCellRef = useRef<Cell | null>(null);
  const devCandidateRef = useRef<Cell | null>(null);
  const getCommitted = useCallback((): Cell | null => shownCellRef.current, []);
  const loc = useLocation(PRECISION, undefined, getCommitted);

  const fix = loc.state.status === 'watching' ? loc.state.fix : null;
  const latestBlock = fix === null ? null : fix.cell;
  const latest = useMemo(
    () => (latestBlock === null ? null : widen(latestBlock, range)),
    [latestBlock, range],
  );
  // Settle on the first fix and forget it when the device stops reporting (adjusted during render, no extra pass).
  let settled = committed;
  if (latest === null) settled = null;
  else if (settled === null) settled = latest;
  if (settled !== committed) setCommitted(settled);

  const devShown = useMemo(() => (devCell === null ? null : widen(devCell, range)), [devCell, range]);
  const shown = devShown ?? settled;
  const shownGeohash = shown === null ? null : shown.geohash;
  shownCellRef.current = shown;
  devCellRef.current = devCell;
  devCandidateRef.current = devCandidate;

  const deviceCandidate =
    fix !== null && latest !== null && latest.geohash !== settled?.geohash && fix.beyond && !fix.coarse
      ? latest
      : null;
  const devMove = devCandidate === null ? null : widen(devCandidate, range);
  const candidate = devCell !== null ? devMove : deviceCandidate;
  const candidateGeohash = candidate === null ? null : candidate.geohash;
  const candidateIsDev = devCell !== null;

  // One timer per candidate. A different candidate (or none) clears it, so the dwell restarts; the same candidate
  // keeps it. Cleanup also covers unmount and location loss.
  useEffect(() => {
    if (candidateGeohash === null) return;
    const id = setTimeout(() => {
      if (candidateIsDev) {
        // The newest pick inside the candidate cell.
        if (devCandidateRef.current !== null) setDevCell(devCandidateRef.current);
        setDevCandidate(null);
      } else {
        setCommitted({ precision: RANGE_PRECISION[range], geohash: candidateGeohash });
      }
    }, DWELL_MS);
    return () => {
      clearTimeout(id);
    };
  }, [candidateGeohash, candidateIsDev, range]);

  const commitMove = useCallback(() => {
    if (latest !== null) setCommitted(latest);
  }, [latest]);

  // An explicit choice, so no dwell: both follow the latest position known for them.
  const setRange = useCallback(
    (next: AreaRange): void => {
      setRangeState(next);
      if (latestBlock !== null) setCommitted(widen(latestBlock, next));
      if (devCandidateRef.current !== null) {
        setDevCell(devCandidateRef.current);
        setDevCandidate(null);
      }
    },
    [latestBlock],
  );

  const setDev = useCallback((point: GeoPoint): { ok: true } | { ok: false; error: GeohashError } => {
    const cur = devCellRef.current;
    if (cur === null) {
      // The first pick is immediate.
      const res = cellFor(point.lat, point.lng, PRECISION);
      if (!res.ok) return { ok: false, error: res.error };
      devCellRef.current = res.cell;
      setDevCell(res.cell);
      setDevCandidate(null);
      return { ok: true };
    }
    const curShown = widen(cur, range);
    const res = assessFix(point, 0, curShown, PRECISION);
    if (!res.ok) return { ok: false, error: res.error };
    const next = res.fix.cell;
    if (next.geohash.startsWith(curShown.geohash)) {
      // Same cell at this range: remember the spot, so that narrowing the range lands on it.
      if (next.geohash !== cur.geohash) {
        devCellRef.current = next;
        setDevCell(next);
      }
      setDevCandidate(null);
    } else if (!res.fix.beyond) {
      setDevCandidate(null);
    } else {
      setDevCandidate(next);
    }
    return { ok: true };
  }, [range]);

  const clearDev = useCallback(() => {
    devCellRef.current = null;
    setDevCell(null);
    setDevCandidate(null);
    if (latest !== null) setCommitted(latest);
  }, [latest]);

  const dev = useMemo<DevOverride>(
    () => ({ active: devShown !== null, cell: devShown, set: setDev, clear: clearDev }),
    [devShown, setDev, clearDev],
  );

  const moved =
    devShown === null &&
    fix !== null &&
    latest !== null &&
    settled !== null &&
    fix.coarse &&
    latest.geohash !== settled.geohash;
  const passStatus = loc.state.status === 'watching' ? null : loc.state.status;
  const source = devShown === null ? 'device' : 'dev-pin';

  const state = useMemo<AreaState>(() => {
    if (shownGeohash !== null) {
      return {
        status: 'located',
        cell: { precision: RANGE_PRECISION[range], geohash: shownGeohash },
        source,
        pending: candidateGeohash === null ? null : { precision: RANGE_PRECISION[range], geohash: candidateGeohash },
        moved,
      };
    }
    // shownGeohash is null only while the device is not watching, so passStatus is set.
    return { status: passStatus ?? 'unavailable' };
  }, [shownGeohash, range, source, candidateGeohash, moved, passStatus]);

  const start = loc.start;
  return useMemo(
    () => ({ state, start, commitMove, range, setRange, dev }),
    [state, start, commitMove, range, setRange, dev],
  );
}
