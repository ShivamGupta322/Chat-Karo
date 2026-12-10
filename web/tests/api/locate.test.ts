import { afterEach, describe, expect, it, vi } from 'vitest';
import type { ApiResult, Http, HttpResponse, PostOptions } from '../../src/api/http';
import { createLocateApi, LOCATE_TIMEOUT_MS, type LocateResult } from '../../src/api/locate';
import {
  createTokenManager,
  type TokenAccess,
  type WithTokenResult,
} from '../../src/api/tokenManager';

const MUC = 'muc.chaterl.localhost';
// The centre of u4pruyd (hard-coded oracle).
// The shortest round-trip form of the double; the lint rule wants 17 significant digits.
// eslint-disable-next-line no-loss-of-precision
const POINT = { lat: 57.64869689941406, lng: 10.407485961914062 };
// Opaque room names (ADR-023): r_ + 26 base32 characters.
const NAME = 'r_nbb4vyrjjtcyurctiqll4i5p6l';
const GOOD = {
  cell: 'u4pruyd',
  precision: 7,
  range: 'block',
  room_jid: `${NAME}@${MUC}`,
};

const respond = (
  status: number,
  body: unknown,
  retryAfterMs: number | null = null,
): ApiResult<HttpResponse> => ({
  ok: true,
  value: { status, body, retryAfterMs },
});

interface Call {
  path: string;
  body: unknown;
  opts: PostOptions;
}

function fakeHttp(results: ApiResult<HttpResponse>[] | ApiResult<HttpResponse>): {
  http: Http;
  calls: Call[];
} {
  const queue = Array.isArray(results) ? [...results] : null;
  const calls: Call[] = [];
  return {
    calls,
    http: {
      postJson: (path, body, opts) => {
        calls.push({ path, body, opts });
        const next = queue === null ? (results as ApiResult<HttpResponse>) : queue.shift();
        return Promise.resolve(next ?? respond(500, null));
      },
    },
  };
}

/** A token source that calls straight through, or answers a fixed failure. */
function fakeTokens(fixed?: WithTokenResult<never>): TokenAccess {
  return {
    getToken: () => Promise.resolve({ ok: true, token: 'tok' }),
    withToken: async <T,>(
      call: (t: string) => Promise<ApiResult<T>>,
    ): Promise<WithTokenResult<T>> => fixed ?? (await call('tok')),
    getStatus: () => ({ kind: 'idle' }),
    subscribe: () => () => undefined,
  };
}

const signal = new AbortController().signal;

async function run(
  r: ApiResult<HttpResponse>,
  tokens: TokenAccess = fakeTokens(),
): Promise<LocateResult> {
  const { http } = fakeHttp(r);
  return createLocateApi({ http, tokens, mucDomain: MUC }).locate(POINT, 'block', signal);
}

const BAD = { ok: false, error: { kind: 'bad-response' } };

describe('createLocateApi request', () => {
  it('posts /locate with the timeout, the signal, the token and exactly {lat, lng, range}', async () => {
    const { http, calls } = fakeHttp(respond(200, GOOD));
    const ctrl = new AbortController();
    const r = await createLocateApi({ http, tokens: fakeTokens(), mucDomain: MUC }).locate(
      POINT,
      'block',
      ctrl.signal,
    );
    expect(r).toEqual({
      ok: true,
      value: { cell: 'u4pruyd', precision: 7, range: 'block', roomJid: `r_nbb4vyrjjtcyurctiqll4i5p6l@${MUC}` },
    });
    expect(calls).toHaveLength(1);
    expect(calls[0]?.path).toBe('/locate');
    expect(calls[0]?.opts).toEqual({ timeoutMs: 10_000, token: 'tok', signal: ctrl.signal });
    expect(LOCATE_TIMEOUT_MS).toBe(10_000);
    expect(Object.keys(calls[0]?.body as object)).toEqual(['lat', 'lng', 'range']);
    expect(JSON.stringify(calls[0]?.body)).toBe(
      '{"lat":57.64869689941406,"lng":10.407485961914062,"range":"block"}',
    );
  });

  it('never forwards extra keys carried by the input: no accuracy, and the range is the argument', async () => {
    const { http, calls } = fakeHttp(respond(200, GOOD));
    const sneaky = { ...POINT, accuracy: 5, range: 'area' } as typeof POINT;
    await createLocateApi({ http, tokens: fakeTokens(), mucDomain: MUC }).locate(sneaky, 'block', signal);
    expect(Object.keys(calls[0]?.body as object)).toEqual(['lat', 'lng', 'range']);
    expect(JSON.stringify(calls[0]?.body)).not.toMatch(/accuracy|"area"/);
  });
});

describe('createLocateApi validation', () => {
  it('tolerates extra keys', async () => {
    expect((await run(respond(200, { ...GOOD, extra: 1 }))).ok).toBe(true);
  });

  it.each([
    [
      'neighbourhood',
      { cell: 'u4pruy', precision: 6, range: 'neighbourhood', room_jid: `r_onaamr6ecnpwtuts625b2ua4c7@${MUC}` },
    ],
    ['area', { cell: 'u4pru', precision: 5, range: 'area', room_jid: `r_45xdkaaa6qptueekayrrugkwqy@${MUC}` }],
  ])('accepts a valid %s answer', async (_n, body) => {
    expect((await run(respond(200, body))).ok).toBe(true);
  });

  it.each([
    ['block', { ...GOOD, room_jid: `r_jamvwvbtr7auaq5khghvmatyiy@${MUC}` }],
    [
      'neighbourhood',
      { cell: 'u4pruy', precision: 6, range: 'neighbourhood', room_jid: GOOD.room_jid },
    ],
    ['area', { cell: 'u4pru', precision: 5, range: 'area', room_jid: GOOD.room_jid }],
  ])('accepts any valid opaque name for any cell (%s)', async (_n, body) => {
    // The client cannot tell which cell a name belongs to (ADR-023); the server is the authority.
    expect((await run(respond(200, body))).ok).toBe(true);
  });

  it.each(['cell', 'precision', 'range', 'room_jid'])(
    'rejects an answer without %s',
    async (key) => {
      const body: Record<string, unknown> = { ...GOOD };
      delete body[key];
      expect(await run(respond(200, body))).toEqual(BAD);
    },
  );

  it.each([
    ['precision 4', { precision: 4 }],
    ['precision 8', { precision: 8 }],
    ["precision '7'", { precision: '7' }],
    ['precision 7.5', { precision: 7.5 }],
    ['US spelling', { range: 'neighborhood' }],
    ['area with precision 7', { range: 'area' }],
    ['a cell with a', { cell: 'u4pruya' }],
    ['a cell with i', { cell: 'u4pruyi' }],
    ['a cell with l', { cell: 'u4pruyl' }],
    ['a cell with o', { cell: 'u4pruyo' }],
    ['an uppercase cell', { cell: 'U4pruyd' }],
    ['a cell of the wrong length', { cell: 'u4pruy' }],
    ['the old g7_ format', { room_jid: `g7_u4pruyd@${MUC}` }],
    ['the old format with the domain upper-cased', { room_jid: 'g7_u4pruyd@MUC' }],
    ['a name one character short', { room_jid: `r_nbb4vyrjjtcyurctiqll4i5p6@${MUC}` }],
    ['a name one character long', { room_jid: `r_nbb4vyrjjtcyurctiqll4i5p6lm@${MUC}` }],
    ['an uppercase name', { room_jid: `r_NBB4VYRJJTCYURCTIQLL4I5P6L@${MUC}` }],
    ['a name with a 0', { room_jid: `r_0bb4vyrjjtcyurctiqll4i5p6l@${MUC}` }],
    ['a name with a 1', { room_jid: `r_1bb4vyrjjtcyurctiqll4i5p6l@${MUC}` }],
    ['a name with an 8', { room_jid: `r_8bb4vyrjjtcyurctiqll4i5p6l@${MUC}` }],
    ['a name with a 9', { room_jid: `r_9bb4vyrjjtcyurctiqll4i5p6l@${MUC}` }],
    ['a name with a dash', { room_jid: `r_-bb4vyrjjtcyurctiqll4i5p6l@${MUC}` }],
    ['a foreign domain', { room_jid: `${NAME}@muc.evil.example` }],
    ['a resource', { room_jid: `${NAME}@${MUC}/nick` }],
    ['a look-alike domain', { room_jid: `${NAME}@mucXchaterl.localhost` }],
    ['a second @', { room_jid: `${NAME}@${MUC}@${MUC}` }],
    ['a missing @', { room_jid: NAME }],
    ['an empty local part', { room_jid: `@${MUC}` }],
    ['a non-string room_jid', { room_jid: 42 }],
    ['a null room_jid', { room_jid: null }],
  ])('rejects %s', async (_n, patch) => {
    expect(await run(respond(200, { ...GOOD, ...patch }))).toEqual(BAD);
  });

  it.each([
    ['null', null],
    ['an array', [GOOD]],
    ['a string', 'x'],
  ])('rejects a %s body', async (_n, body) => {
    expect(await run(respond(200, body))).toEqual(BAD);
  });

  it('rejects a 201', async () => {
    expect(await run(respond(201, GOOD))).toEqual(BAD);
  });
});

describe('createLocateApi error mapping', () => {
  it.each([500, 502, 503, 504])('http %d -> unavailable carrying retryAfterMs', async (status) => {
    expect(await run(respond(status, { error: 'x' }, 5000))).toEqual({
      ok: false,
      error: { kind: 'unavailable', retryAfterMs: 5000 },
    });
  });

  it('http 429 -> unavailable carrying retryAfterMs (a rate limit is a wait)', async () => {
    expect(await run(respond(429, { error: 'rate_limited' }, 3000))).toEqual({
      ok: false,
      error: { kind: 'unavailable', retryAfterMs: 3000 },
    });
  });

  it('http 429 without retry-after -> unavailable (null)', async () => {
    expect(await run(respond(429, { error: 'rate_limited' }))).toEqual({
      ok: false,
      error: { kind: 'unavailable', retryAfterMs: null },
    });
  });

  it('http 409 implausible_move -> implausible-move carrying retryAfterMs', async () => {
    expect(await run(respond(409, { error: 'implausible_move' }, 120_000))).toEqual({
      ok: false,
      error: { kind: 'implausible-move', retryAfterMs: 120_000 },
    });
  });

  it('http 409 implausible_move without retry-after -> implausible-move (null)', async () => {
    expect(await run(respond(409, { error: 'implausible_move' }))).toEqual({
      ok: false,
      error: { kind: 'implausible-move', retryAfterMs: null },
    });
  });

  it('http 409 with another code or no code -> bad-response', async () => {
    expect(await run(respond(409, { error: 'conflict' }, 5000))).toEqual(BAD);
    expect(await run(respond(409, null, 5000))).toEqual(BAD);
    expect(await run(respond(409, { message: 'x' }))).toEqual(BAD);
  });

  it('http 429 and 409 are never reached by the other statuses', async () => {
    expect(await run(respond(403, { error: 'implausible_move' }, 5000))).toEqual(BAD);
    expect(await run(respond(404, { error: 'rate_limited' }, 5000))).toEqual(BAD);
  });

  it('http 503 without retry-after -> unavailable (null)', async () => {
    expect(await run(respond(503, null))).toEqual({
      ok: false,
      error: { kind: 'unavailable', retryAfterMs: null },
    });
  });

  it.each([
    ['timeout', { kind: 'timeout' }],
    ['network', { kind: 'network' }],
  ] as const)('%s -> unavailable (null)', async (_n, error) => {
    expect(await run({ ok: false, error })).toEqual({
      ok: false,
      error: { kind: 'unavailable', retryAfterMs: null },
    });
  });

  it.each(['unavailable', 'stopped'] as const)(
    'token reason %s -> unavailable (null)',
    async (reason) => {
      const tokens = fakeTokens({ ok: false, error: { kind: 'token', reason } });
      expect(await run(respond(200, GOOD), tokens)).toEqual({
        ok: false,
        error: { kind: 'unavailable', retryAfterMs: null },
      });
    },
  );

  it('token reason offline -> offline', async () => {
    const tokens = fakeTokens({ ok: false, error: { kind: 'token', reason: 'offline' } });
    expect(await run(respond(200, GOOD), tokens)).toEqual({
      ok: false,
      error: { kind: 'offline' },
    });
  });

  it('token reason identity-invalid -> identity-invalid', async () => {
    const tokens = fakeTokens({ ok: false, error: { kind: 'token', reason: 'identity-invalid' } });
    expect(await run(respond(200, GOOD), tokens)).toEqual({
      ok: false,
      error: { kind: 'identity-invalid' },
    });
  });

  it('unauthorized -> bad-response', async () => {
    const tokens = fakeTokens({ ok: false, error: { kind: 'unauthorized' } });
    expect(await run(respond(200, GOOD), tokens)).toEqual(BAD);
  });

  it.each([400, 401, 404, 405, 413, 415])('http %d -> bad-response', async (status) => {
    // 401 reaches here only through a token source that does not retry. 429 is no longer here: it
    // is a rate limit and maps to unavailable (ADR-026, tested above).
    expect(await run(respond(status, { error: 'invalid_location' }))).toEqual(BAD);
  });

  it('a non-200 2xx -> bad-response', async () => {
    expect(await run(respond(204, null))).toEqual(BAD);
  });

  it('http bad-response -> bad-response', async () => {
    expect(await run({ ok: false, error: { kind: 'bad-response' } })).toEqual(BAD);
  });

  it('aborted -> aborted', async () => {
    expect(await run({ ok: false, error: { kind: 'aborted' } })).toEqual({
      ok: false,
      error: { kind: 'aborted' },
    });
  });

  it('never rejects, even when the token source throws', async () => {
    const tokens: TokenAccess = {
      ...fakeTokens(),
      withToken: () => Promise.reject(new Error('boom')),
    };
    expect(await run(respond(200, GOOD), tokens)).toEqual(BAD);
  });
});

describe('createLocateApi with the real token manager', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  type Renewed = ApiResult<{ nickname: string; token: string; expiresIn: number }>;
  const CRED = {
    jid: `u${'a'.repeat(32)}@chaterl.localhost`,
    xmppPassword: `xp1_${'b'.repeat(32)}`,
    nickname: 'Alice_1',
  };

  function setup(
    httpResults: ApiResult<HttpResponse>[],
    renewResults: Renewed[],
  ): { locate: ReturnType<typeof createLocateApi>; calls: Call[]; renews: { n: number } } {
    const { http, calls } = fakeHttp(httpResults);
    const renews = { n: 0 };
    const tokens = createTokenManager({
      renew: () => {
        renews.n += 1;
        return Promise.resolve(renewResults.shift() ?? { ok: false, error: { kind: 'network' } });
      },
      online: { isOnline: () => true, subscribe: () => () => undefined },
    });
    tokens.start(CRED, { token: 'first', expiresIn: 3600 });
    return { locate: createLocateApi({ http, tokens, mucDomain: MUC }), calls, renews };
  }

  const unauthorized = respond(401, { error: 'unauthorized' });
  const renewed = (token: string): Renewed => ({
    ok: true,
    value: { nickname: 'Alice_1', token, expiresIn: 3600 },
  });

  it('401 -> renew -> 200: ok with two locate calls and one renew', async () => {
    const { locate, calls, renews } = setup(
      [unauthorized, respond(200, GOOD)],
      [renewed('second')],
    );
    expect((await locate.locate(POINT, 'block', signal)).ok).toBe(true);
    expect(calls).toHaveLength(2);
    expect(calls.map((c) => c.opts.token)).toEqual(['first', 'second']);
    expect(renews.n).toBe(1);
  });

  it('401 twice -> bad-response, no third call', async () => {
    const { locate, calls } = setup(
      [unauthorized, unauthorized, respond(200, GOOD)],
      [renewed('second')],
    );
    expect(await locate.locate(POINT, 'block', signal)).toEqual(BAD);
    expect(calls).toHaveLength(2);
  });

  it('a renew 401 -> identity-invalid', async () => {
    const { locate, calls } = setup(
      [unauthorized],
      [{ ok: false, error: { kind: 'http', status: 401, code: 'unauthorized', retryAfterMs: null } }],
    );
    expect(await locate.locate(POINT, 'block', signal)).toEqual({
      ok: false,
      error: { kind: 'identity-invalid' },
    });
    expect(calls).toHaveLength(1);
  });
});

describe('createLocateApi is silent', () => {
  it('makes no console calls on success or failure', async () => {
    const spies = (['log', 'info', 'warn', 'error', 'debug'] as const).map((m) =>
      vi.spyOn(console, m).mockImplementation(() => undefined),
    );
    await run(respond(200, GOOD));
    await run(respond(503, null));
    await run(respond(200, { ...GOOD, cell: 'bad' }));
    await run({ ok: false, error: { kind: 'network' } });
    for (const s of spies) expect(s).not.toHaveBeenCalled();
    vi.restoreAllMocks();
  });
});
