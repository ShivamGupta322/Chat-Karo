import { act, renderHook } from '@testing-library/react';
import { StrictMode, type ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { RoomAssignment } from '../../src/geo';
import { useEnteredNotice } from '../../src/geo/useEnteredNotice';

const cellOf = (geohash: string) => ({ precision: 7, geohash }) as const;
const assigned = (geohash: string): RoomAssignment => ({
  status: 'assigned',
  cell: cellOf(geohash),
  room: { jid: 'r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost', cell: geohash },
});
const NONE: RoomAssignment = { status: 'none', room: null };
const FAILED: RoomAssignment = {
  status: 'failed',
  cell: cellOf('u4pruye'),
  reason: 'unavailable',
  room: null,
};

beforeEach(() => {
  vi.useFakeTimers();
});
afterEach(() => {
  vi.useRealTimers();
});

function mount(initial: RoomAssignment, wrapper?: (p: { children: ReactNode }) => React.JSX.Element) {
  return renderHook(({ a }: { a: RoomAssignment }) => useEnteredNotice(a), {
    initialProps: { a: initial },
    wrapper,
  });
}

describe('useEnteredNotice', () => {
  it('announces nothing for the first assignment', () => {
    const { result } = mount(NONE);
    expect(result.current).toBeNull();
    const { result: r2, rerender } = mount(NONE);
    rerender({ a: assigned('u4pruyd') });
    expect(r2.current).toBeNull();
  });

  it('announces a second assignment in a different area, then clears it after 10 s', () => {
    const { result, rerender } = mount(assigned('u4pruyd'));
    rerender({ a: { status: 'assigning', cell: cellOf('u4pruye'), room: assigned('u4pruyd').room } });
    expect(result.current).toBeNull();
    rerender({ a: assigned('u4pruye') });
    expect(result.current).toBe('u4pruye');
    act(() => {
      vi.advanceTimersByTime(9_999);
    });
    expect(result.current).toBe('u4pruye');
    act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(result.current).toBeNull();
    expect(vi.getTimerCount()).toBe(0);
  });

  it('announces nothing when the same area is assigned again', () => {
    const { result, rerender } = mount(assigned('u4pruyd'));
    rerender({ a: assigned('u4pruyd') });
    expect(result.current).toBeNull();
  });

  it('none clears the notice and the next assignment announces nothing', () => {
    const { result, rerender } = mount(assigned('u4pruyd'));
    rerender({ a: assigned('u4pruye') });
    expect(result.current).toBe('u4pruye');
    rerender({ a: NONE });
    expect(result.current).toBeNull();
    rerender({ a: assigned('u4pruyf') });
    expect(result.current).toBeNull();
  });

  it('failed clears the notice but remembers the area', () => {
    const { result, rerender } = mount(assigned('u4pruyd'));
    rerender({ a: assigned('u4pruye') });
    expect(result.current).toBe('u4pruye');
    rerender({ a: FAILED });
    expect(result.current).toBeNull();
    rerender({ a: assigned('u4pruyf') });
    expect(result.current).toBe('u4pruyf');
  });

  it('a newer notice replaces the old one and restarts the timer', () => {
    const { result, rerender } = mount(assigned('u4pruyd'));
    rerender({ a: assigned('u4pruye') });
    act(() => {
      vi.advanceTimersByTime(6_000);
    });
    rerender({ a: assigned('u4pruyf') });
    expect(result.current).toBe('u4pruyf');
    act(() => {
      vi.advanceTimersByTime(6_000);
    });
    expect(result.current).toBe('u4pruyf');
    act(() => {
      vi.advanceTimersByTime(4_000);
    });
    expect(result.current).toBeNull();
  });

  it('honours a custom duration and clears its timer on unmount', () => {
    const { result, rerender, unmount } = renderHook(
      ({ a }: { a: RoomAssignment }) => useEnteredNotice(a, 500),
      { initialProps: { a: assigned('u4pruyd') } },
    );
    rerender({ a: assigned('u4pruye') });
    expect(result.current).toBe('u4pruye');
    act(() => {
      vi.advanceTimersByTime(500);
    });
    expect(result.current).toBeNull();
    rerender({ a: assigned('u4pruyf') });
    expect(vi.getTimerCount()).toBe(1);
    unmount();
    expect(vi.getTimerCount()).toBe(0);
  });

  it('does not announce the first assignment twice under StrictMode, and still announces a real change', () => {
    const wrapper = ({ children }: { children: ReactNode }): React.JSX.Element => (
      <StrictMode>{children}</StrictMode>
    );
    const { result, rerender } = mount(assigned('u4pruyd'), wrapper);
    expect(result.current).toBeNull();
    rerender({ a: assigned('u4pruye') });
    expect(result.current).toBe('u4pruye');
  });

  it('returns only an area code', () => {
    const { result, rerender } = mount(assigned('u4pruyd'));
    rerender({ a: assigned('u4pruye') });
    expect(result.current).toMatch(/^[0-9b-hjkmnp-z]{7}$/);
  });
});
