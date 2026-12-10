import { act, renderHook } from '@testing-library/react';
import { StrictMode, type ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useArea } from '../../src/geo/useArea';
import { createFakeGeolocation, installGeo, uninstallGeo, type FakeGeolocation } from '../helpers/fakeGeolocation';

const A = { lat: 57.64911, lng: 10.40744 }; // u4pruyd
const A_SAME_CELL = { lat: 57.6492, lng: 10.4075 }; // u4pruyd
const B = { lat: 57.64911, lng: 10.4087 }; // u4pruye
const C = { lat: 51.5074, lng: -0.1278 }; // gcpvj0d
const NEAR_EDGE = { lat: 57.64911, lng: 10.40834 }; // u4pruye, about 10 m past u4pruyd's east edge

let geo: FakeGeolocation;

function advance(ms: number): void {
  act(() => {
    vi.advanceTimersByTime(ms);
  });
}

beforeEach(() => {
  vi.useFakeTimers();
  geo = createFakeGeolocation();
  installGeo({ geolocation: geo, permissions: null, secure: true });
});

afterEach(() => {
  uninstallGeo();
  vi.useRealTimers();
});

function mountLocated(): ReturnType<typeof renderHook<ReturnType<typeof useArea>, unknown>> {
  const hook = renderHook(() => useArea());
  act(() => {
    hook.result.current.start();
  });
  act(() => {
    geo.emit(A.lat, A.lng);
  });
  return hook;
}

describe('useArea', () => {
  it('starts idle and commits to the first device fix', () => {
    const { result } = renderHook(() => useArea());
    expect(result.current.state).toEqual({ status: 'idle' });
    act(() => {
      result.current.start();
    });
    expect(result.current.state).toEqual({ status: 'requesting' });
    act(() => {
      geo.emit(A.lat, A.lng);
    });
    expect(result.current.state).toEqual({
      status: 'located',
      cell: { precision: 7, geohash: 'u4pruyd' },
      source: 'device',
      pending: null,
      moved: false,
    });
  });

  it('a fix 31 m past the edge shows pending, switches after exactly 10 s and then clears pending', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    expect(result.current.state).toEqual({
      status: 'located',
      cell: { precision: 7, geohash: 'u4pruyd' },
      source: 'device',
      pending: { precision: 7, geohash: 'u4pruye' },
      moved: false,
    });
    advance(9_999);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' } });
    advance(1);
    expect(result.current.state).toEqual({
      status: 'located',
      cell: { precision: 7, geohash: 'u4pruye' },
      source: 'device',
      pending: null,
      moved: false,
    });
  });

  it('a fix only 10 m past the edge never becomes pending', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(NEAR_EDGE.lat, NEAR_EDGE.lng);
    });
    expect(result.current.state).toMatchObject({ pending: null });
    advance(30_000);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' }, pending: null });
  });

  it('a fix with a large accuracy needs a larger margin', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng, 60); // 31 m past, margin 60 m
    });
    expect(result.current.state).toMatchObject({ pending: null });
    advance(30_000);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' } });
  });

  it('going back into the committed cell during the dwell clears pending and never commits', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    advance(5_000);
    act(() => {
      geo.emit(A.lat, A.lng);
    });
    expect(result.current.state).toMatchObject({ pending: null });
    advance(30_000);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' }, pending: null });
  });

  it('a different candidate restarts the dwell: B then C at 5 s commits C at 15 s, never B', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    advance(5_000);
    act(() => {
      geo.emit(C.lat, C.lng);
    });
    expect(result.current.state).toMatchObject({ pending: { geohash: 'gcpvj0d' } });
    advance(9_999);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' } });
    advance(1);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'gcpvj0d' }, pending: null });
  });

  it('the same candidate seen again keeps the original timer: B at 0 and 5 s commits at 10 s', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    advance(5_000);
    act(() => {
      geo.emit(B.lat, B.lng + 0.00001, 5);
    });
    expect(result.current.state).toMatchObject({ pending: { geohash: 'u4pruye' } });
    advance(4_999);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' } });
    advance(1);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruye' }, pending: null });
  });

  it('a deeper fix in the candidate cell after a shallow one still becomes the candidate (flag dedupe)', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(NEAR_EDGE.lat, NEAR_EDGE.lng); // u4pruye, 10 m past: not beyond
    });
    expect(result.current.state).toMatchObject({ pending: null });
    act(() => {
      geo.emit(B.lat, B.lng); // same geohash, now 31 m past: beyond
    });
    expect(result.current.state).toMatchObject({ pending: { geohash: 'u4pruye' } });
    advance(10_000);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruye' } });
  });

  it('a coarse fix elsewhere raises moved, no pending and no timer; commitMove switches', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng, 2000);
    });
    expect(result.current.state).toEqual({
      status: 'located',
      cell: { precision: 7, geohash: 'u4pruyd' },
      source: 'device',
      pending: null,
      moved: true,
    });
    expect(vi.getTimerCount()).toBe(0);
    advance(60_000);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' }, moved: true });
    act(() => {
      result.current.commitMove();
    });
    expect(result.current.state).toEqual({
      status: 'located',
      cell: { precision: 7, geohash: 'u4pruye' },
      source: 'device',
      pending: null,
      moved: false,
    });
  });

  it('denied during the dwell gives denied and leaves no timer', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    expect(vi.getTimerCount()).toBe(1);
    act(() => {
      geo.fail(1);
    });
    expect(result.current.state).toEqual({ status: 'denied' });
    expect(vi.getTimerCount()).toBe(0);
    advance(30_000);
    expect(result.current.state).toEqual({ status: 'denied' });
  });

  it('unmounting during the dwell leaves no timer', () => {
    const { unmount } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    expect(vi.getTimerCount()).toBe(1);
    unmount();
    expect(vi.getTimerCount()).toBe(0);
  });

  it('survives StrictMode: one candidate, one timer, one switch', () => {
    const wrapper = ({ children }: { children: ReactNode }): React.JSX.Element => (
      <StrictMode>{children}</StrictMode>
    );
    const { result, unmount } = renderHook(() => useArea(), { wrapper });
    act(() => {
      result.current.start();
    });
    act(() => {
      geo.emit(A.lat, A.lng);
    });
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    expect(vi.getTimerCount()).toBe(1);
    advance(10_000);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruye' }, pending: null });
    expect(vi.getTimerCount()).toBe(0);
    unmount();
  });

  it('judges the next fix against the cell committed by the dwell, not the previous one', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    advance(10_000);
    // Back in A: 43 m past B's west edge, so a fresh candidate for u4pruyd.
    act(() => {
      geo.emit(A.lat, A.lng);
    });
    expect(result.current.state).toMatchObject({
      cell: { geohash: 'u4pruye' },
      pending: { geohash: 'u4pruyd' },
    });
  });

  it('dev: the first pick is immediate; a second pick beyond the margin waits 10 s', () => {
    const { result } = mountLocated();
    act(() => {
      result.current.dev.set(A);
    });
    expect(result.current.state).toMatchObject({
      source: 'dev-pin',
      cell: { geohash: 'u4pruyd' },
      pending: null,
    });
    act(() => {
      result.current.dev.set(B);
    });
    expect(result.current.state).toMatchObject({
      cell: { geohash: 'u4pruyd' },
      pending: { geohash: 'u4pruye' },
    });
    expect(result.current.dev.cell).toEqual({ precision: 7, geohash: 'u4pruyd' });
    advance(9_999);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' } });
    advance(1);
    expect(result.current.state).toMatchObject({
      source: 'dev-pin',
      cell: { geohash: 'u4pruye' },
      pending: null,
    });
    expect(result.current.dev.cell).toEqual({ precision: 7, geohash: 'u4pruye' });
  });

  it('dev: a pick 10 m past the edge does nothing, and a pick back inside cancels the dwell', () => {
    const { result } = mountLocated();
    act(() => {
      result.current.dev.set(A);
    });
    act(() => {
      result.current.dev.set(NEAR_EDGE);
    });
    expect(result.current.state).toMatchObject({ pending: null });
    advance(30_000);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' }, pending: null });
    act(() => {
      result.current.dev.set(B);
    });
    advance(4_000);
    act(() => {
      result.current.dev.set(A);
    });
    expect(result.current.state).toMatchObject({ pending: null });
    advance(30_000);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' } });
  });

  it('dev: B then C restarts the dwell; clear() during a dwell drops it and returns to the device cell at once', () => {
    const { result } = mountLocated();
    act(() => {
      result.current.dev.set(A);
    });
    act(() => {
      result.current.dev.set(B);
    });
    advance(5_000);
    act(() => {
      result.current.dev.set(C);
    });
    expect(result.current.state).toMatchObject({ pending: { geohash: 'gcpvj0d' } });
    advance(9_999);
    expect(result.current.state).toMatchObject({ cell: { geohash: 'u4pruyd' } });
    act(() => {
      result.current.dev.clear();
    });
    expect(result.current.state).toEqual({
      status: 'located',
      cell: { precision: 7, geohash: 'u4pruyd' },
      source: 'device',
      pending: null,
      moved: false,
    });
    expect(vi.getTimerCount()).toBe(0);
  });

  it('after unmount no timer remains (dev dwell)', () => {
    const { result, unmount } = mountLocated();
    act(() => {
      result.current.dev.set(A);
    });
    act(() => {
      result.current.dev.set(B);
    });
    expect(vi.getTimerCount()).toBe(1);
    unmount();
    expect(vi.getTimerCount()).toBe(0);
  });

  it('keeps the same state object across a same-cell device fix', () => {
    const { result } = mountLocated();
    const before = result.current.state;
    act(() => {
      geo.emit(A_SAME_CELL.lat, A_SAME_CELL.lng);
    });
    expect(result.current.state).toBe(before);
  });

  it('keeps the same state object when moved stays true across more coarse fixes elsewhere', () => {
    const { result } = mountLocated();
    act(() => {
      geo.emit(B.lat, B.lng, 2000);
    });
    const before = result.current.state;
    act(() => {
      geo.emit(C.lat, C.lng, 3000);
    });
    expect(result.current.state).toBe(before);
  });

  it('a valid dev spot becomes a dev-pin; an invalid one reports an error and changes nothing', () => {
    const { result } = mountLocated();
    let res: ReturnType<typeof result.current.dev.set> | undefined;
    act(() => {
      res = result.current.dev.set(B);
    });
    expect(res).toEqual({ ok: true });
    expect(result.current.state).toEqual({
      status: 'located',
      cell: { precision: 7, geohash: 'u4pruye' },
      source: 'dev-pin',
      pending: null,
      moved: false,
    });
    expect(result.current.dev.active).toBe(true);
    const before = result.current.state;
    act(() => {
      res = result.current.dev.set({ lat: 99, lng: 0 });
    });
    expect(res).toEqual({ ok: false, error: 'lat-out-of-range' });
    expect(result.current.state).toBe(before);
    act(() => {
      res = result.current.dev.set({ lat: 0, lng: 999 });
    });
    expect(res).toEqual({ ok: false, error: 'lng-out-of-range' });
    expect(result.current.state).toBe(before);
  });

  it('setting a dev spot in the same cell keeps the same state reference', () => {
    const { result } = mountLocated();
    act(() => {
      result.current.dev.set(B);
    });
    const before = result.current.state;
    act(() => {
      result.current.dev.set({ lat: 57.6491, lng: 10.4088 });
    });
    expect(result.current.state).toBe(before);
  });

  it('dev.clear returns to the latest device cell', () => {
    const { result } = mountLocated();
    act(() => {
      result.current.dev.set(C);
    });
    act(() => {
      geo.emit(B.lat, B.lng);
    });
    // Still the dev spot; the device moved in the background.
    expect(result.current.state).toMatchObject({ source: 'dev-pin' });
    act(() => {
      result.current.dev.clear();
    });
    expect(result.current.dev.active).toBe(false);
    expect(result.current.state).toEqual({
      status: 'located',
      cell: { precision: 7, geohash: 'u4pruye' },
      source: 'device',
      pending: null,
      moved: false,
    });
  });

  it('dev.clear without a device fix falls back to the device status', () => {
    const { result } = renderHook(() => useArea());
    act(() => {
      result.current.start();
    });
    act(() => {
      geo.fail(1);
    });
    act(() => {
      result.current.dev.set(A);
    });
    expect(result.current.state).toMatchObject({ status: 'located', source: 'dev-pin' });
    act(() => {
      result.current.dev.clear();
    });
    expect(result.current.state).toEqual({ status: 'denied' });
  });

  it('a device that becomes denied while located leaves the area denied', () => {
    const { result } = mountLocated();
    act(() => {
      geo.fail(1);
    });
    expect(result.current.state).toEqual({ status: 'denied' });
  });

  it('forgets the committed cell when the device stops watching, then commits afresh', () => {
    const { result } = mountLocated();
    act(() => {
      geo.fail(1);
    });
    act(() => {
      result.current.start();
    });
    act(() => {
      geo.emit(C.lat, C.lng);
    });
    expect(result.current.state).toMatchObject({
      status: 'located',
      cell: { geohash: 'gcpvj0d' },
      moved: false,
    });
  });

  it('never exposes coordinates in its state', () => {
    const { result } = mountLocated();
    act(() => {
      result.current.dev.set(B);
    });
    const json = JSON.stringify(result.current.state);
    expect(json).not.toContain('57.6');
    expect(json).not.toContain('10.4');
    expect(json).not.toMatch(/lat|lng/i);
  });

  it('dev.cell is null, then the cell after set (same ref on a same-cell set), then null after clear', () => {
    const { result } = mountLocated();
    expect(result.current.dev.cell).toBeNull();
    act(() => {
      result.current.dev.set(B);
    });
    const cell = result.current.dev.cell;
    expect(cell).toEqual({ precision: 7, geohash: 'u4pruye' });
    const dev = result.current.dev;
    act(() => {
      result.current.dev.set({ lat: 57.6491, lng: 10.4088 });
    });
    expect(result.current.dev.cell).toBe(cell);
    expect(result.current.dev).toBe(dev);
    act(() => {
      result.current.dev.clear();
    });
    expect(result.current.dev.cell).toBeNull();
  });
});

describe('useArea range (ADR-030)', () => {
  // About 138 m north of u4pruy's north edge, in u4pruz.
  const NEXT_NEIGHBOURHOOD = { lat: 57.652, lng: 10.4095 };
  type Hook = ReturnType<typeof mountLocated>;
  const setRange = ({ result }: Hook, range: 'block' | 'neighbourhood' | 'area'): void => {
    act(() => {
      result.current.setRange(range);
    });
  };
  const fix = (p: { lat: number; lng: number }): void => {
    act(() => {
      geo.emit(p.lat, p.lng);
    });
  };
  const dev = ({ result }: Hook, p: { lat: number; lng: number }): void => {
    act(() => {
      result.current.dev.set(p);
    });
  };

  it('starts at block; each range applies at once, both ways, with no new fix', () => {
    const hook = mountLocated();
    expect(hook.result.current.range).toBe('block');
    setRange(hook, 'area');
    expect(hook.result.current.range).toBe('area');
    expect(hook.result.current.state).toMatchObject({ cell: { precision: 5, geohash: 'u4pru' }, pending: null });
    setRange(hook, 'neighbourhood');
    expect(hook.result.current.state).toMatchObject({ cell: { precision: 6, geohash: 'u4pruy' } });
    setRange(hook, 'block');
    expect(hook.result.current.state).toMatchObject({ cell: { precision: 7, geohash: 'u4pruyd' }, pending: null });
  });

  it('a range chosen before sharing the location applies to the first fix', () => {
    const hook = renderHook(() => useArea());
    setRange(hook, 'area');
    act(() => {
      hook.result.current.start();
    });
    fix(A);
    expect(hook.result.current.state).toMatchObject({ cell: { precision: 5, geohash: 'u4pru' } });
  });

  it('moving between blocks of one neighbourhood changes nothing; narrowing lands on the latest block', () => {
    const hook = mountLocated();
    setRange(hook, 'neighbourhood');
    fix(B);
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruy' }, pending: null });
    advance(20_000);
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruy' }, pending: null });
    setRange(hook, 'block');
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruye' }, pending: null });
  });

  it('leaving the neighbourhood waits out the dwell, which moving on inside the next one does not restart', () => {
    const hook = mountLocated();
    setRange(hook, 'neighbourhood');
    fix(NEXT_NEIGHBOURHOOD);
    expect(hook.result.current.state).toMatchObject({
      cell: { geohash: 'u4pruy' },
      pending: { precision: 6, geohash: 'u4pruz' },
    });
    advance(5_000);
    fix({ lat: 57.654, lng: 10.4095 });
    advance(4_999);
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruy' } });
    advance(1);
    expect(hook.result.current.state).toMatchObject({ cell: { precision: 6, geohash: 'u4pruz' }, pending: null });
  });

  it('changing the range ends a pending move at the latest position', () => {
    const hook = mountLocated();
    fix(B);
    expect(hook.result.current.state).toMatchObject({ pending: { geohash: 'u4pruye' } });
    setRange(hook, 'neighbourhood');
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruy' }, pending: null });
    setRange(hook, 'block');
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruye' }, pending: null });
  });

  it('dev pin: follows the range, and remembers the newest pick inside the wider cell', () => {
    const hook = mountLocated();
    dev(hook, A);
    setRange(hook, 'neighbourhood');
    dev(hook, B);
    expect(hook.result.current.state).toMatchObject({ source: 'dev-pin', cell: { geohash: 'u4pruy' }, pending: null });
    expect(hook.result.current.dev.cell).toEqual({ precision: 6, geohash: 'u4pruy' });
    setRange(hook, 'block');
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruye' }, pending: null });
  });

  it('dev pin: a move at a wider range lands on the newest pick; going back to the device keeps the range', () => {
    const hook = mountLocated();
    dev(hook, A);
    setRange(hook, 'neighbourhood');
    dev(hook, NEXT_NEIGHBOURHOOD);
    expect(hook.result.current.state).toMatchObject({ pending: { precision: 6, geohash: 'u4pruz' } });
    advance(10_000);
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruz' }, pending: null });
    act(() => {
      hook.result.current.dev.clear();
    });
    expect(hook.result.current.state).toMatchObject({ source: 'device', cell: { geohash: 'u4pruy' } });
  });

  it('a coarse fix elsewhere offers the manual switch at the chosen range only', () => {
    const hook = mountLocated();
    setRange(hook, 'neighbourhood');
    act(() => {
      geo.emit(B.lat, B.lng, 5_000);
    });
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruy' }, moved: false });
    act(() => {
      geo.emit(C.lat, C.lng, 5_000);
    });
    expect(hook.result.current.state).toMatchObject({ cell: { geohash: 'u4pruy' }, moved: true });
    act(() => {
      hook.result.current.commitMove();
    });
    expect(hook.result.current.state).toMatchObject({ cell: { precision: 6, geohash: 'gcpvj0' }, moved: false });
  });
});
