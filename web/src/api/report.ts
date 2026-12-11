// POST /api/report (ADR-033): report a message to the operator. Never throws, never logs.
import { statusError, type ApiResult, type Http } from './http';
import type { TokenAccess } from './tokenManager';

export const REPORT_TIMEOUT_MS = 10_000;
export const REPORT_REASONS = ['spam', 'harassment', 'inappropriate', 'other'] as const;
export type ReportReason = (typeof REPORT_REASONS)[number];
export type ReportResult = 'ok' | 'too-many' | 'failed';

export interface ReportApi {
  report: (roomJid: string, messageId: string, reason: ReportReason) => Promise<ReportResult>;
}

export function createReportApi(o: { http: Http; tokens: TokenAccess }): ReportApi {
  return {
    async report(roomJid, messageId, reason) {
      try {
        const r = await o.tokens.withToken(async (token): Promise<ApiResult<null>> => {
          const reply = await o.http.postJson(
            '/report',
            { room_jid: roomJid, message_id: messageId, reason },
            { timeoutMs: REPORT_TIMEOUT_MS, token },
          );
          if (!reply.ok) return reply;
          const failure = statusError(reply.value, 204);
          return failure === null ? { ok: true, value: null } : { ok: false, error: failure };
        });
        if (r.ok) return 'ok';
        return r.error.kind === 'http' && r.error.status === 429 ? 'too-many' : 'failed';
      } catch {
        return 'failed';
      }
    },
  };
}
