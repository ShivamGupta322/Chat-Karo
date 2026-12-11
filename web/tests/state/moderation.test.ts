import { describe, expect, it, vi } from 'vitest';
import { BLOCK_LIST_KEY, createBlockListStore } from '../../src/api/blockList';
import { createReportApi } from '../../src/api/report';
import type { ApiResult, Http, HttpResponse } from '../../src/api/http';
import type { TokenAccess } from '../../src/api/tokenManager';
import { createBlockList, isBlocked } from '../../src/state/moderation';
import { createMemoryStorage } from '../helpers/memoryStorage';

describe('isBlocked', () => {
  it.each([
    ['Bob', true],
    ['bob', true],
    ['BOB-2', true],
    ['bobby', false],
    ['bob-x', false],
    ['bob-2-3', false],
    ['__proto__', false],
  ])('Bob blocked: %s -> %s', (nick, expected) => {
    expect(isBlocked(['Bob'], nick)).toBe(expected);
  });
});

describe('block list', () => {
  it('blocks, unblocks and survives a reload', () => {
    const storage = createMemoryStorage();
    const store = createBlockListStore({ slot: null, storage: () => storage });
    const list = createBlockList(store);
    const heard = vi.fn();
    const stop = list.subscribe(heard);
    list.block('bob');
    list.block('carol');
    list.block('BOB');
    expect(list.get()).toEqual(['BOB', 'carol']);
    expect(createBlockList(store).get()).toEqual(['BOB', 'carol']);
    list.unblock('bob');
    expect(list.get()).toEqual(['carol']);
    expect(heard).toHaveBeenCalledTimes(4);
    stop();
    list.unblock('carol');
    expect(heard).toHaveBeenCalledTimes(4);
    expect(storage.getItem(BLOCK_LIST_KEY)).toBeNull();
  });

  it.each(['{', '{}', '7', 'null'])('a broken entry (%s) is an empty list', (raw) => {
    const storage = createMemoryStorage();
    storage.setItem(BLOCK_LIST_KEY, raw);
    expect(createBlockListStore({ slot: null, storage: () => storage }).load()).toEqual([]);
  });

  it('works without storage, and drops entries that are not names', () => {
    const none = createBlockListStore({
      slot: null,
      storage: () => {
        throw new Error('denied');
      },
    });
    const list = createBlockList(none);
    list.block('bob');
    expect(list.get()).toEqual(['bob']);
    const storage = createMemoryStorage();
    storage.setItem(`${BLOCK_LIST_KEY}.two`, JSON.stringify(['bob', 7, '', 'x'.repeat(65)]));
    expect(createBlockListStore({ slot: 'two', storage: () => storage }).load()).toEqual(['bob']);
  });
});

describe('createReportApi', () => {
  const tokens = {
    withToken: (call: (t: string) => Promise<unknown>) => call('tok'),
  } as unknown as TokenAccess;
  const status = (s: number): ApiResult<HttpResponse> => ({
    ok: true,
    value: { status: s, body: null, retryAfterMs: null },
  });

  it('posts exactly the room, the message id and the reason', async () => {
    const postJson = vi.fn(() => Promise.resolve(status(204)));
    const api = createReportApi({ http: { postJson }, tokens });
    expect(await api.report('r@m', 'id1', 'spam')).toBe('ok');
    expect(postJson).toHaveBeenCalledWith(
      '/report',
      { room_jid: 'r@m', message_id: 'id1', reason: 'spam' },
      expect.objectContaining({ token: 'tok' }),
    );
  });

  it.each<[string, ApiResult<HttpResponse> | Error, string]>([
    ['429', status(429), 'too-many'],
    ['404', status(404), 'failed'],
    ['200', status(200), 'failed'],
    ['no network', { ok: false, error: { kind: 'network' } }, 'failed'],
    ['a throw', new Error('x'), 'failed'],
  ])('%s -> %s', async (_n, result, expected) => {
    const http: Http = {
      postJson: () => (result instanceof Error ? Promise.reject(result) : Promise.resolve(result)),
    };
    expect(await createReportApi({ http, tokens }).report('r@m', 'i', 'other')).toBe(expected);
  });
});
