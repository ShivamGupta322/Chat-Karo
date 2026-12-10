// POST /api/places (ADR-031): the names of the seeded places inside a cell, most prominent first. Never throws,
// never logs. Names only decorate the room label, so every failure is the same: null, and the caller shows the
// area code. Imported only by geo/ and main.tsx, like api/locate (lint-enforced).
import { isRecord, statusError, type ApiResult, type Http } from './http';
import type { TokenAccess } from './tokenManager';

export const PLACES_TIMEOUT_MS = 10_000;
const MAX_PLACES = 5;
const MAX_NAME = 60;

export interface PlacesApi {
  /** The place names of a cell ([] = none known), or null when they could not be read. Never rejects. */
  places: (geohash: string) => Promise<readonly string[] | null>;
}

function validate(body: unknown, geohash: string): string[] | null {
  if (!isRecord(body) || body.cell !== geohash || !Array.isArray(body.places)) return null;
  const names: string[] = [];
  for (const place of body.places.slice(0, MAX_PLACES) as unknown[]) {
    if (!isRecord(place) || typeof place.name !== 'string') return null;
    const name = place.name.trim();
    if (name === '' || name.length > MAX_NAME) return null;
    names.push(name);
  }
  return names;
}

export function createPlacesApi(o: { http: Http; tokens: TokenAccess }): PlacesApi {
  return {
    async places(geohash) {
      try {
        const r = await o.tokens.withToken(async (token): Promise<ApiResult<unknown>> => {
          const reply = await o.http.postJson(
            '/places',
            { cell: geohash },
            { timeoutMs: PLACES_TIMEOUT_MS, token },
          );
          if (!reply.ok) return reply;
          const failure = statusError(reply.value, 200);
          if (failure !== null) return { ok: false, error: failure };
          return { ok: true, value: reply.value.body };
        });
        return r.ok ? validate(r.value, geohash) : null;
      } catch {
        return null;
      }
    },
  };
}
