// Client-side movement hysteresis (ADR-024). Pure geometry: no console, storage or network.
// A fix's point and accuracy are only ever arguments here; they are never stored or returned.
// The result is a FixAssessment: a Cell plus two booleans.
import { cellFor, type Cell, type CellPrecision, type GeoPoint } from './cell';
import { decodeGeohashBounds, wrapLng, type GeohashError } from './geohash';

/** Smallest margin past the committed cell's edge before a fix counts as "left". */
export const MIN_MARGIN_M = 25;
/** Largest margin, whatever the accuracy claims. */
export const MAX_MARGIN_M = 100;
/** A fix less accurate than this (e.g. an IP-located desktop) never switches the room by itself. */
export const COARSE_ACCURACY_M = 1000;
/** How long a candidate area must stay the candidate before the switch. */
export const DWELL_MS = 10_000;
/** How long "You entered Area X." stays visible. */
export const ENTERED_NOTICE_MS = 10_000;

/** Mean Earth radius 6 371 008.8 m times pi / 180. */
const METRES_PER_DEGREE = 111_194.93;

/** What a fix tells the rest of the app: its cell and two flags. No point, no accuracy. */
export interface FixAssessment {
  readonly cell: Cell;
  /** Clearly outside the committed cell (or nothing is committed yet). */
  readonly beyond: boolean;
  /** Accuracy worse than COARSE_ACCURACY_M. */
  readonly coarse: boolean;
}

/** null, NaN, negative or infinite -> MAX_MARGIN_M; otherwise the accuracy clamped to [MIN, MAX]. */
export function requiredMarginM(accuracyM: number | null): number {
  if (accuracyM === null || !Number.isFinite(accuracyM) || accuracyM < 0) return MAX_MARGIN_M;
  return Math.min(MAX_MARGIN_M, Math.max(MIN_MARGIN_M, accuracyM));
}

/**
 * Metres from the point to the cell's rectangle: 0 inside or on the edge. Equirectangular, longitude
 * difference wrapped at +-180, cos taken at the nearest point's latitude. Always finite; an unusable
 * input (non-finite point, invalid geohash) gives 0, i.e. never "outside".
 */
export function distanceOutsideM(point: GeoPoint, cell: Cell): number {
  if (!Number.isFinite(point.lat) || !Number.isFinite(point.lng)) return 0;
  const res = decodeGeohashBounds(cell.geohash);
  if (!res.ok) return 0;
  const { south, north, west, east } = res.bounds;
  const nearestLat = Math.min(north, Math.max(south, point.lat));
  const dLat = Math.abs(point.lat - nearestLat);
  const centreLng = (west + east) / 2;
  const halfWidth = (east - west) / 2;
  const dLngFromCentre = Math.abs(wrapLng(point.lng - centreLng));
  const dLng = Math.max(0, dLngFromCentre - halfWidth);
  const dx = dLng * METRES_PER_DEGREE * Math.cos((nearestLat * Math.PI) / 180);
  const dy = dLat * METRES_PER_DEGREE;
  const d = Math.hypot(dx, dy);
  return Number.isFinite(d) ? d : 0;
}

export function assessFix(
  point: GeoPoint,
  accuracyM: number | null,
  committed: Cell | null,
  precision: CellPrecision,
): { ok: true; fix: FixAssessment } | { ok: false; error: GeohashError } {
  const res = cellFor(point.lat, point.lng, precision);
  if (!res.ok) return res;
  const cell = res.cell;
  const beyond =
    committed === null
      ? true
      : cell.geohash.startsWith(committed.geohash) // the committed cell may be wider (ADR-030)
        ? false
        : distanceOutsideM(point, committed) >= requiredMarginM(accuracyM);
  const coarse = accuracyM !== null && Number.isFinite(accuracyM) && accuracyM > COARSE_ACCURACY_M;
  return { ok: true, fix: { cell, beyond, coarse } };
}
