import { MAX_BLOCKED, type BlockListStore } from '../api';

/** The people blocked on this device, by nickname (ADR-033). */
export interface BlockList {
  /** The same array until the list changes; newest first. */
  get: () => readonly string[];
  block: (nick: string) => void;
  unblock: (nick: string) => void;
  subscribe: (cb: () => void) => () => void;
}

const fold = (nick: string): string => nick.toLowerCase();

/**
 * Is this room nickname one of the blocked people? Nicknames differ by more than case, and someone in the room
 * twice appears as "name-2", so that counts too.
 */
export function isBlocked(list: readonly string[], nick: string): boolean {
  const n = fold(nick);
  const base = n.replace(/-\d{1,2}$/, '');
  return list.some((b) => fold(b) === n || fold(b) === base);
}

export function createBlockList(store: BlockListStore): BlockList {
  let names: readonly string[] = store.load();
  const listeners = new Set<() => void>();
  const set = (next: readonly string[]): void => {
    names = next;
    store.save(next);
    for (const cb of [...listeners]) cb();
  };
  const without = (nick: string): string[] => names.filter((n) => fold(n) !== fold(nick));
  return {
    get: () => names,
    block(nick) {
      set([nick, ...without(nick)].slice(0, MAX_BLOCKED));
    },
    unblock(nick) {
      set(without(nick));
    },
    subscribe(cb) {
      listeners.add(cb);
      return () => {
        listeners.delete(cb);
      };
    },
  };
}
