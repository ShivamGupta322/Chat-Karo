// POST /api/locate (ADR-018, ADR-019 D3, ADR-026: 429 = a rate limit, retried like an outage; 409 implausible_move =
// the server refuses a jump that is too fast for the time that passed, retried later by the assigner). The body is the centre of the caller's cell at the chosen range
// (ADR-030) and that range: exactly three fields. Never throws, never logs: every outcome is a value.
// Room names are opaque (ADR-023): the client checks the SHAPE of room_jid (r_ + 26 base32 characters
// @ the MUC domain), not that it belongs to the cell. It cannot: the name is an HMAC under a server-side key.
import { isRecord, statusError, type ApiError, type ApiResult, type Http } from './http';
import type { TokenAccess } from './tokenManager';

export const LOCATE_TIMEOUT_MS = 10_000;

export interface LocatePoint {
  readonly lat: number;
  readonly lng: number;
}
export type LocateRange = 'block' | 'neighbourhood' | 'area';
export interface LocateAnswer {
  cell: string;
  precision: 5 | 6 | 7;
  range: LocateRange;
  roomJid: string;
}
export type LocateFailure =
  | { kind: 'unavailable'; retryAfterMs: number | null }
  | { kind: 'implausible-move'; retryAfterMs: number | null }
  | { kind: 'offline' }
  | { kind: 'identity-invalid' }
  | { kind: 'bad-response' }
  | { kind: 'aborted' };
export type LocateResult = { ok: true; value: LocateAnswer } | { ok: false; error: LocateFailure };
export interface LocateApi {
  /** Never rejects. */
  locate: (point: LocatePoint, range: LocateRange, signal: AbortSignal) => Promise<LocateResult>;
}

const ROOM_LOCAL_RE = /^r_[a-z2-7]{26}$/;
const CELL_RE = /^[0-9b-hjkmnp-z]{5,7}$/;
const RANGE_PRECISION: Record<LocateRange, 5 | 6 | 7> = { block: 7, neighbourhood: 6, area: 5 };
const UNAVAILABLE_STATUSES = new Set([500, 502, 503, 504]);
const BAD: LocateFailure = { kind: 'bad-response' };

function isRange(v: unknown): v is LocateRange {
  return v === 'block' || v === 'neighbourhood' || v === 'area';
}

function failureFor(e: ApiError): LocateFailure {
  switch (e.kind) {
    case 'network':
    case 'timeout':
      return { kind: 'unavailable', retryAfterMs: null };
    case 'aborted':
      return { kind: 'aborted' };
    case 'bad-response':
      return BAD;
    case 'http':
      // 429 (rate limited) is a wait, like 503. Any other 409 is unexpected.
      if (UNAVAILABLE_STATUSES.has(e.status) || e.status === 429) {
        return { kind: 'unavailable', retryAfterMs: e.retryAfterMs };
      }
      if (e.status === 409 && e.code === 'implausible_move') {
        return { kind: 'implausible-move', retryAfterMs: e.retryAfterMs };
      }
      return BAD;
  }
}

function validate(body: unknown, mucDomain: string): LocateAnswer | null {
  if (!isRecord(body)) return null;
  const { cell, precision, range, room_jid: roomJid } = body;
  if (typeof cell !== 'string' || !CELL_RE.test(cell)) return null;
  if (precision !== 5 && precision !== 6 && precision !== 7) return null;
  if (cell.length !== precision) return null;
  if (!isRange(range) || RANGE_PRECISION[range] !== precision) return null;
  if (typeof roomJid !== 'string') return null;
  // Local part, then exactly the MUC domain: no resource, no second '@', no foreign domain.
  const at = roomJid.indexOf('@');
  if (at !== 28) return null;
  if (!ROOM_LOCAL_RE.test(roomJid.slice(0, at))) return null;
  if (roomJid.slice(at + 1) !== mucDomain) return null;
  return { cell, precision, range, roomJid };
}

export function createLocateApi(o: {
  http: Http;
  tokens: TokenAccess;
  mucDomain: string;
}): LocateApi {
  return {
    async locate(point, range, signal) {
      try {
        const call = async (token: string): Promise<ApiResult<unknown>> => {
          // Built field by field on purpose: never spread the input (no accuracy).
          const r = await o.http.postJson(
            '/locate',
            { lat: point.lat, lng: point.lng, range },
            { timeoutMs: LOCATE_TIMEOUT_MS, token, signal },
          );
          if (!r.ok) return r;
          const failure = statusError(r.value, 200);
          if (failure !== null) return { ok: false, error: failure };
          return { ok: true, value: r.value.body };
        };
        const r = await o.tokens.withToken(call);
        if (r.ok) {
          const answer = validate(r.value, o.mucDomain);
          return answer === null ? { ok: false, error: BAD } : { ok: true, value: answer };
        }
        const e = r.error;
        if (e.kind === 'token') {
          if (e.reason === 'offline') return { ok: false, error: { kind: 'offline' } };
          if (e.reason === 'identity-invalid') return { ok: false, error: { kind: 'identity-invalid' } };
          return { ok: false, error: { kind: 'unavailable', retryAfterMs: null } };
        }
        // A second 401 after one renew and one retry: retrying the same way cannot help.
        if (e.kind === 'unauthorized') return { ok: false, error: BAD };
        return { ok: false, error: failureFor(e) };
      } catch {
        return { ok: false, error: BAD };
      }
    },
  };
}
