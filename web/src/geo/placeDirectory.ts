import type { PlacesApi } from '../api/places';

/** Place names by cell, for this page only: each cell is asked for once, a failed one again when next needed. */
export interface PlaceDirectory {
  /** The known place names of a cell; [] while unknown. */
  names: (geohash: string) => readonly string[];
  request: (geohash: string) => void;
  subscribe: (cb: () => void) => () => void;
  /** Changes whenever `names` may answer differently. */
  getVersion: () => number;
}

const NONE: readonly string[] = [];
const MAX_CELLS = 100;

export function createPlaceDirectory(api: PlacesApi): PlaceDirectory {
  const known = new Map<string, readonly string[]>();
  const pending = new Set<string>();
  const listeners = new Set<() => void>();
  let version = 0;
  return {
    names: (geohash) => known.get(geohash) ?? NONE,
    request(geohash) {
      if (known.has(geohash) || pending.has(geohash)) return;
      pending.add(geohash);
      void api.places(geohash).then((names) => {
        pending.delete(geohash);
        if (names === null) return;
        // Oldest out: a Map keeps insertion order.
        const oldest = known.keys().next();
        if (known.size >= MAX_CELLS && oldest.done !== true) known.delete(oldest.value);
        known.set(geohash, names);
        if (names.length === 0) return;
        version += 1;
        for (const cb of [...listeners]) cb();
      });
    },
    subscribe(cb) {
      listeners.add(cb);
      return () => {
        listeners.delete(cb);
      };
    },
    getVersion: () => version,
  };
}
