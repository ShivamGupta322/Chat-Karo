import type { LocateRange } from '../api/locate';
import { decodeGeohashBounds, encodeGeohash, type GeohashError } from './geohash';

/** 7 = Block (~150 m cells), 6 = Neighborhood (~1 km), 5 = Area (~5 km), ADR-001. */
export type CellPrecision = 5 | 6 | 7;

/** How far the chat reaches, narrowest first. */
export type AreaRange = LocateRange;
export const RANGES: readonly AreaRange[] = ['block', 'neighbourhood', 'area'];
export const RANGE_PRECISION: Readonly<Record<AreaRange, CellPrecision>> = {
  block: 7,
  neighbourhood: 6,
  area: 5,
};
const PRECISION_RANGE: Readonly<Record<CellPrecision, AreaRange>> = {
  5: 'area',
  6: 'neighbourhood',
  7: 'block',
};

export function rangeOf(cell: Cell): AreaRange {
  return PRECISION_RANGE[cell.precision];
}

/**
 * The cell of `range` that contains `cell`: geohash cells nest, so it is a prefix. A cell cannot be narrowed:
 * one already at or above the range is returned as it is.
 */
export function widen(cell: Cell, range: AreaRange): Cell {
  const precision = RANGE_PRECISION[range];
  if (precision >= cell.precision) return cell;
  return { precision, geohash: cell.geohash.slice(0, precision) };
}

/** The only location-derived value allowed outside geo/. It carries no coordinates. */
export interface Cell {
  readonly precision: CellPrecision;
  readonly geohash: string;
}

export type CellResult = { ok: true; cell: Cell } | { ok: false; error: GeohashError };

export function cellFor(lat: number, lng: number, precision: CellPrecision): CellResult {
  const res = encodeGeohash(lat, lng, precision);
  if (!res.ok) return res;
  return { ok: true, cell: { precision, geohash: res.geohash } };
}

/** A raw point. It is turned into a Cell (or a request body) at once and never kept. */
export interface GeoPoint {
  readonly lat: number;
  readonly lng: number;
}

export type CellCentreResult = { ok: true; point: GeoPoint } | { ok: false; error: 'invalid-geohash' };

/** The midpoint of the cell: the only location that ever leaves geo/ (via api/locate.ts, ADR-019 D3). */
export function cellCentre(cell: Cell): CellCentreResult {
  const res = decodeGeohashBounds(cell.geohash);
  if (!res.ok) return res;
  const { south, north, west, east } = res.bounds;
  return { ok: true, point: { lat: (south + north) / 2, lng: (west + east) / 2 } };
}
