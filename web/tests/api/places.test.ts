import { describe, expect, it } from 'vitest';
import type { ApiResult, Http, HttpResponse, PostOptions } from '../../src/api/http';
import { createPlacesApi, PLACES_TIMEOUT_MS } from '../../src/api/places';
import type { TokenAccess } from '../../src/api/tokenManager';

const CELL = 'u4pruyd';
const respond = (status: number, body: unknown): ApiResult<HttpResponse> => ({
  ok: true,
  value: { status, body, retryAfterMs: null },
});

function setup(result: ApiResult<HttpResponse> | Error) {
  const calls: { path: string; body: unknown; opts: PostOptions }[] = [];
  const http: Http = {
    postJson: (path, body, opts) => {
      calls.push({ path, body, opts });
      return result instanceof Error ? Promise.reject(result) : Promise.resolve(result);
    },
  };
  const tokens = {
    withToken: (call: (t: string) => Promise<unknown>) => call('tok'),
  } as unknown as TokenAccess;
  return { calls, get: () => createPlacesApi({ http, tokens }).places(CELL) };
}

const named = (...names: unknown[]) => ({ cell: CELL, places: names.map((name) => ({ name, kind: 'x' })) });

describe('createPlacesApi', () => {
  it('posts exactly the cell, with the token, and answers the names in order', async () => {
    const { calls, get } = setup(respond(200, named('Central Library', ' Café Nord ')));
    expect(await get()).toEqual(['Central Library', 'Café Nord']);
    expect(calls).toEqual([
      { path: '/places', body: { cell: CELL }, opts: { timeoutMs: PLACES_TIMEOUT_MS, token: 'tok' } },
    ]);
  });

  it('no place is an empty list, and more than five are cut', async () => {
    expect(await setup(respond(200, named())).get()).toEqual([]);
    expect(await setup(respond(200, named('1', '2', '3', '4', '5', '6'))).get()).toHaveLength(5);
  });

  it.each<[string, ApiResult<HttpResponse> | Error]>([
    ['another cell', respond(200, { ...named('A'), cell: 'u4pruye' })],
    ['no list', respond(200, { cell: CELL })],
    ['a name that is not text', respond(200, named(7))],
    ['an empty name', respond(200, named('  '))],
    ['an endless name', respond(200, named('x'.repeat(61)))],
    ['a place that is not an object', respond(200, { cell: CELL, places: [null] })],
    ['not an object', respond(200, 'x')],
    ['429', respond(429, { error: 'rate_limited' })],
    ['503', respond(503, null)],
    ['no network', { ok: false, error: { kind: 'network' } }],
    ['a throw', new Error('boom')],
  ])('%s -> null', async (_name, result) => {
    expect(await setup(result).get()).toBeNull();
  });
});
