// The nicknames blocked on this device (ADR-033). Never throws; storage that is missing or broken means no list.
export const BLOCK_LIST_KEY = 'nearby.blocked.v1';
export const MAX_BLOCKED = 200;
const MAX_NAME = 64;

export interface BlockListStore {
  load(): string[];
  save(names: readonly string[]): void;
}

export function createBlockListStore(o: {
  slot: string | null;
  storage?: () => Storage;
}): BlockListStore {
  const key = o.slot === null ? BLOCK_LIST_KEY : `${BLOCK_LIST_KEY}.${o.slot}`;
  const storage = o.storage ?? ((): Storage => window.localStorage);
  return {
    load() {
      try {
        const v: unknown = JSON.parse(storage().getItem(key) ?? '[]');
        if (!Array.isArray(v)) return [];
        return (v as unknown[])
          .filter((n): n is string => typeof n === 'string' && n !== '' && n.length <= MAX_NAME)
          .slice(0, MAX_BLOCKED);
      } catch {
        return [];
      }
    },
    save(names) {
      try {
        if (names.length === 0) storage().removeItem(key);
        else storage().setItem(key, JSON.stringify(names));
      } catch {
        // Private mode or full storage: the list lasts as long as the page.
      }
    },
  };
}
