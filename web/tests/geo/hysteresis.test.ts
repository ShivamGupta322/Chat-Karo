import { describe, expect, it } from 'vitest';
import { cellFor, type Cell } from '../../src/geo/cell';
import {
  COARSE_ACCURACY_M,
  DWELL_MS,
  ENTERED_NOTICE_MS,
  MAX_MARGIN_M,
  MIN_MARGIN_M,
  assessFix,
  distanceOutsideM,
  requiredMarginM,
} from '../../src/geo/hysteresis';

const D: Cell = { precision: 7, geohash: 'u4pruyd' };
// Hand-computed edges of u4pruyd (a p7 cell is 0.001373291015625 deg on both sides).
const NORTH = 57.649383544921875;
const EAST = 10.408172607421875;
const A = { lat: 57.64911, lng: 10.40744 }; // inside u4pruyd
const B = { lat: 57.64911, lng: 10.4087 }; // u4pruye, 31.38 m past the east edge
const M_PER_DEG = 111_194.93;

function cellOf(lat: number, lng: number): Cell {
  const res = cellFor(lat, lng, 7);
  if (!res.ok) throw new Error('bad test point');
  return res.cell;
}

describe('constants', () => {
  it('match the decided values', () => {
    expect([MIN_MARGIN_M, MAX_MARGIN_M, COARSE_ACCURACY_M, DWELL_MS, ENTERED_NOTICE_MS]).toEqual([
      25, 100, 1000, 10_000, 10_000,
    ]);
  });
});

describe('requiredMarginM', () => {
  it.each([
    [null, 100],
    [Number.NaN, 100],
    [-1, 100],
    [Number.POSITIVE_INFINITY, 100],
    [0, 25],
    [10, 25],
    [60, 60],
    [500, 100],
  ])('accuracy %s -> %s m', (accuracy, expected) => {
    expect(requiredMarginM(accuracy)).toBe(expected);
  });
});

describe('distanceOutsideM', () => {
  it('is 0 inside the cell and on its east edge', () => {
    expect(distanceOutsideM(A, D)).toBe(0);
    expect(distanceOutsideM({ lat: 57.64911, lng: EAST }, D)).toBe(0);
  });

  it('spot B is about 31.38 m past the east edge (0.000527393 deg x 111 194.93 x cos 57.649 deg)', () => {
    expect(distanceOutsideM(B, D)).toBeCloseTo(31.38, 0);
    expect(Math.abs(distanceOutsideM(B, D) - 31.38)).toBeLessThan(0.5);
  });

  it('north of the cell is the latitude difference in metres', () => {
    const d = distanceOutsideM({ lat: NORTH + 0.0002, lng: 10.40744 }, D);
    expect(Math.abs(d - 0.0002 * M_PER_DEG)).toBeLessThan(0.05); // 22.239 m
  });

  it('beyond a corner is the hypotenuse of both offsets', () => {
    const d = distanceOutsideM({ lat: NORTH + 0.0002, lng: EAST + 0.0003 }, D);
    // dy 22.239 m, dx 0.0003 x 111194.93 x cos(57.6494 deg) = 17.84 m -> 28.51 m
    expect(Math.abs(d - 28.51)).toBeLessThan(0.1);
  });

  it('handles the antimeridian in both directions: 0.0001 deg = 11.12 m', () => {
    expect(Math.abs(distanceOutsideM({ lat: 0, lng: -179.9999 }, cellOf(0, 179.9999)) - 11.12)).toBeLessThan(0.2);
    expect(Math.abs(distanceOutsideM({ lat: 0, lng: 179.9999 }, cellOf(0, -179.9999)) - 11.12)).toBeLessThan(0.2);
  });

  it('stays finite and small along a pole row (longitudes converge)', () => {
    const cell = cellOf(89.9999, 10);
    const d = distanceOutsideM({ lat: 89.9999, lng: 100 }, cell);
    expect(Number.isFinite(d)).toBe(true);
    expect(d).toBeLessThan(50);
    expect(distanceOutsideM({ lat: 90, lng: -170 }, cell)).toBeLessThan(50);
  });

  it('is never NaN or negative over a spread of points and cells', () => {
    const lats = [-90, -89.9999, -45, -0.0001, 0, 0.0001, 33.3, 57.64911, 89.9999, 90];
    const lngs = [-180, -179.9999, -90, -0.0001, 0, 0.0001, 10.4, 90, 179.9999, 180];
    for (const la of lats) {
      for (const ln of lngs) {
        const cell = cellOf(la, ln);
        for (const pla of lats) {
          for (const pln of lngs) {
            const d = distanceOutsideM({ lat: pla, lng: pln }, cell);
            expect(Number.isNaN(d)).toBe(false);
            expect(Number.isFinite(d)).toBe(true);
            expect(d).toBeGreaterThanOrEqual(0);
          }
        }
      }
    }
  });

  it('treats unusable input as inside rather than throwing', () => {
    expect(distanceOutsideM({ lat: Number.NaN, lng: 0 }, D)).toBe(0);
    expect(distanceOutsideM(A, { precision: 7, geohash: 'not valid!' })).toBe(0);
  });
});

describe('assessFix', () => {
  it('with nothing committed is beyond', () => {
    const res = assessFix(A, 10, null, 7);
    expect(res).toEqual({ ok: true, fix: { cell: D, beyond: true, coarse: false } });
  });

  it('in the committed cell is not beyond', () => {
    expect(assessFix(A, 0, D, 7)).toEqual({ ok: true, fix: { cell: D, beyond: false, coarse: false } });
  });

  it('10 m past the edge is not beyond', () => {
    // 10 m / (111194.93 x cos 57.649 deg) = 0.000168 deg east of the edge.
    const res = assessFix({ lat: 57.64911, lng: EAST + 0.000168 }, 0, D, 7);
    expect(res).toMatchObject({ ok: true, fix: { cell: { geohash: 'u4pruye' }, beyond: false } });
  });

  it('spot B is beyond with accuracy 0 and not beyond with accuracy 60', () => {
    expect(assessFix(B, 0, D, 7)).toMatchObject({ ok: true, fix: { beyond: true } });
    expect(assessFix(B, 60, D, 7)).toMatchObject({ ok: true, fix: { beyond: false } });
    expect(assessFix(B, null, D, 7)).toMatchObject({ ok: true, fix: { beyond: false } });
  });

  it('flags a fix worse than 1000 m as coarse', () => {
    expect(assessFix(B, 2000, D, 7)).toMatchObject({ ok: true, fix: { coarse: true } });
    expect(assessFix(B, 1000, D, 7)).toMatchObject({ ok: true, fix: { coarse: false } });
    expect(assessFix(B, Number.NaN, D, 7)).toMatchObject({ ok: true, fix: { coarse: false } });
  });

  it('rejects an invalid latitude', () => {
    expect(assessFix({ lat: 91, lng: 0 }, 0, D, 7)).toEqual({ ok: false, error: 'lat-out-of-range' });
  });

  it('returns exactly cell, beyond and coarse: no point, no accuracy', () => {
    const res = assessFix(B, 12.5, D, 7);
    if (!res.ok) throw new Error('expected ok');
    expect(Object.keys(res.fix).sort()).toEqual(['beyond', 'cell', 'coarse']);
    const json = JSON.stringify(res);
    expect(json).not.toContain('57.6');
    expect(json).not.toContain('10.4');
    expect(json).not.toContain('12.5');
  });
});
