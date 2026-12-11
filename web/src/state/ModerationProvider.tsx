import { createContext, useContext, useSyncExternalStore, type ReactNode } from 'react';
import type { ReportApi } from '../api';
import { createBlockList, type BlockList } from './moderation';

export interface Moderation {
  blocks: BlockList;
  report: ReportApi['report'];
}

/** Without a provider blocking lasts as long as the page, and reports fail. */
const ModerationContext = createContext<Moderation>({
  blocks: createBlockList({ load: () => [], save: () => undefined }),
  report: () => Promise.resolve('failed'),
});

export function ModerationProvider({
  moderation,
  children,
}: {
  moderation: Moderation;
  children: ReactNode;
}): React.JSX.Element {
  return <ModerationContext.Provider value={moderation}>{children}</ModerationContext.Provider>;
}

export function useModeration(): Moderation & { blocked: readonly string[] } {
  const m = useContext(ModerationContext);
  const blocked = useSyncExternalStore(m.blocks.subscribe, m.blocks.get);
  return { ...m, blocked };
}
