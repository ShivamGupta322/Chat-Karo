import { act, renderHook } from '@testing-library/react';
import type { ReactNode } from 'react';
import { describe, expect, it, vi } from 'vitest';
import { PlacesProvider, createPlaceDirectory, usePlaceNames } from '../../src/geo';

const flush = async (): Promise<void> => {
  await act(async () => {
    for (let i = 0; i < 5; i++) await Promise.resolve();
  });
};

describe('createPlaceDirectory', () => {
  it('asks once per cell, then remembers; "no place" counts as an answer', async () => {
    const places = vi.fn((cell: string) => Promise.resolve(cell === 'a' ? ['Library'] : []));
    const dir = createPlaceDirectory({ places });
    const heard = vi.fn();
    dir.subscribe(heard);
    expect(dir.names('a')).toEqual([]);
    dir.request('a');
    dir.request('a');
    dir.request('b');
    await flush();
    dir.request('a');
    dir.request('b');
    expect(places.mock.calls).toEqual([['a'], ['b']]);
    expect(dir.names('a')).toEqual(['Library']);
    expect(dir.names('b')).toEqual([]);
    expect(heard).toHaveBeenCalledTimes(1);
  });

  it('a failure is asked again the next time', async () => {
    const places = vi.fn<(cell: string) => Promise<string[] | null>>(() => Promise.resolve(['Library']));
    places.mockResolvedValueOnce(null);
    const dir = createPlaceDirectory({ places });
    dir.request('a');
    await flush();
    expect(dir.names('a')).toEqual([]);
    dir.request('a');
    await flush();
    expect(dir.names('a')).toEqual(['Library']);
  });

  it('forgets the oldest cells beyond 100', async () => {
    const dir = createPlaceDirectory({ places: (cell) => Promise.resolve([cell]) });
    for (let i = 0; i <= 100; i++) dir.request(`c${String(i)}`);
    await flush();
    expect(dir.names('c0')).toEqual([]);
    expect(dir.names('c1')).toEqual(['c1']);
    expect(dir.names('c100')).toEqual(['c100']);
  });
});

describe('usePlaceNames', () => {
  it('looks up the cell and the one being moved into, and re-renders with the names', async () => {
    const places = vi.fn((cell: string) => Promise.resolve([`Place ${cell}`]));
    const directory = createPlaceDirectory({ places });
    const wrapper = ({ children }: { children: ReactNode }): React.JSX.Element => (
      <PlacesProvider directory={directory}>{children}</PlacesProvider>
    );
    const { result, rerender } = renderHook(
      ({ pending }: { pending: string | null }) => {
        const names = usePlaceNames('a', pending);
        return [...names('a'), ...names('b')];
      },
      { wrapper, initialProps: { pending: null as string | null } },
    );
    expect(result.current).toEqual([]);
    await flush();
    expect(result.current).toEqual(['Place a']);
    rerender({ pending: 'b' });
    await flush();
    expect(result.current).toEqual(['Place a', 'Place b']);
    expect(places).toHaveBeenCalledTimes(2);
  });

  it('knows no place without a provider', () => {
    const { result } = renderHook(() => usePlaceNames('a', null)('a'));
    expect(result.current).toEqual([]);
  });
});
