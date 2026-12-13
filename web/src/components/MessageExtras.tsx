import { useEffect, useRef, useState, type ReactNode } from 'react';
import type { ReactionMap } from '../state/room';
import { MESSAGE_MENU_TEXT, REACTION_TEXT, REPLY_TEXT } from '../ui/text';
import { MORE_REACTIONS, REACTION_EMOJIS, type ChatMessage, type ReactionEmoji } from '../xmpp';

export interface ReactionCount {
  emoji: ReactionEmoji;
  count: number;
  mine: boolean;
  /** Who reacted with it, in the order they did; never blocked people. */
  nicks: string[];
}

/** Counts per emoji for one message: quick emoji first, then the rest by first use. Skips blocked people. */
export function countReactions(
  byNick: ReadonlyMap<string, { emojis: readonly ReactionEmoji[] }> | undefined,
  selfNick: string | null,
  isBlocked: (nick: string) => boolean,
): ReactionCount[] {
  if (byNick === undefined) return [];
  const by = new Map<ReactionEmoji, ReactionCount>();
  for (const [nick, r] of byNick) {
    const own = nick === selfNick;
    if (!own && isBlocked(nick)) continue;
    for (const emoji of r.emojis) {
      const c = by.get(emoji) ?? { emoji, count: 0, mine: false, nicks: [] };
      c.count += 1;
      c.mine ||= own;
      c.nicks.push(nick);
      by.set(emoji, c);
    }
  }
  const quick: readonly string[] = REACTION_EMOJIS;
  const rank = (e: string): number => {
    const i = quick.indexOf(e);
    return i === -1 ? quick.length : i;
  };
  // Array.prototype.sort is stable, so emoji outside the quick set keep their first-use order.
  return [...by.values()].sort((a, b) => rank(a.emoji) - rank(b.emoji));
}

/** Our current set on one message, as last echoed by the room. */
export function myReactions(reactions: ReactionMap, messageId: string, selfNick: string | null): ReactionEmoji[] {
  if (selfNick === null) return [];
  return [...(reactions.get(messageId)?.get(selfNick)?.emojis ?? [])];
}

/** A small panel under a message. Focuses its first button; Escape closes it (the opener takes focus back). */
function Popover({
  label,
  own,
  onClose,
  children,
}: {
  label: string;
  own: boolean;
  onClose: () => void;
  children: ReactNode;
}): React.JSX.Element {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    ref.current?.querySelector('button')?.focus();
  }, []);
  return (
    <div
      ref={ref}
      role="group"
      aria-label={label}
      onKeyDown={(e) => {
        if (e.key === 'Escape') {
          e.stopPropagation();
          onClose();
        }
      }}
      className={`mt-1 max-w-full rounded-2xl border border-line bg-surface p-1 shadow-card animate-dialog-in ${
        own ? 'self-end' : 'self-start'
      }`}
    >
      {children}
    </div>
  );
}

export function ReactionChips({
  counts,
  own,
  openEmoji,
  onOpen,
}: {
  counts: ReactionCount[];
  own: boolean;
  /** The chip whose "who reacted" panel is open. */
  openEmoji: ReactionEmoji | null;
  onOpen: (emoji: ReactionEmoji) => void;
}): React.JSX.Element | null {
  if (counts.length === 0) return null;
  return (
    <div className={`mt-1 flex flex-wrap gap-1 ${own ? 'justify-end' : 'justify-start'}`}>
      {counts.map(({ emoji, count, mine }) => (
        <button
          key={emoji}
          type="button"
          data-emoji={emoji}
          aria-expanded={openEmoji === emoji}
          aria-label={REACTION_TEXT.chip(emoji, count, mine)}
          onClick={() => {
            onOpen(emoji);
          }}
          className={`inline-flex min-h-7 cursor-pointer items-center gap-1 rounded-full border px-2 text-xs tabular-nums text-ink transition-colors duration-150 hover:bg-surface-sunken ${
            mine ? 'border-accent-ink bg-accent-soft' : 'border-line bg-surface'
          }`}
        >
          <span aria-hidden="true">{emoji}</span>
          <span aria-hidden="true">{count}</span>
        </button>
      ))}
    </div>
  );
}

/** Who reacted with one emoji, and a button to add or remove ours. */
export function ReactorsPanel({
  item,
  own,
  canReact,
  selfNick,
  onToggle,
  onClose,
}: {
  item: ReactionCount;
  own: boolean;
  canReact: boolean;
  selfNick: string | null;
  onToggle: (emoji: ReactionEmoji) => void;
  onClose: () => void;
}): React.JSX.Element {
  // Ours first, as "You".
  const names = [...item.nicks].sort((a, b) => Number(b === selfNick) - Number(a === selfNick));
  return (
    <Popover label={REACTION_TEXT.reactors(item.emoji)} own={own} onClose={onClose}>
      <div className="grid gap-1 px-2 py-1 text-sm">
        <p className="m-0 text-xs font-semibold text-bubble-meta">
          <span aria-hidden="true">{item.emoji} </span>
          {REACTION_TEXT.reactedBy(item.count)}
        </p>
        <ul className="m-0 grid max-h-40 list-none gap-0.5 overflow-y-auto p-0">
          {names.map((n) => (
            <li key={n} className="truncate text-ink">
              {n === selfNick ? 'You' : n}
            </li>
          ))}
        </ul>
        {canReact && (
          <button
            type="button"
            onClick={() => {
              onToggle(item.emoji);
              onClose();
            }}
            className="min-h-9 cursor-pointer rounded-full px-3 text-left text-sm font-medium text-accent-ink hover:bg-surface-sunken"
          >
            {item.mine ? REACTION_TEXT.remove(item.emoji) : REACTION_TEXT.add(item.emoji)}
          </button>
        )}
        {!canReact && (
          <button
            type="button"
            onClick={onClose}
            className="min-h-9 cursor-pointer rounded-full px-3 text-left text-sm text-ink-muted hover:bg-surface-sunken"
          >
            {REACTION_TEXT.close}
          </button>
        )}
      </div>
    </Popover>
  );
}

function EmojiButton({
  emoji,
  on,
  onPick,
}: {
  emoji: ReactionEmoji;
  on: boolean;
  onPick: (emoji: ReactionEmoji) => void;
}): React.JSX.Element {
  return (
    <button
      type="button"
      aria-pressed={on}
      aria-label={on ? REACTION_TEXT.remove(emoji) : REACTION_TEXT.add(emoji)}
      onClick={() => {
        onPick(emoji);
      }}
      className="size-9 cursor-pointer rounded-full text-lg transition-transform duration-150 ease-snappy hover:bg-surface-sunken active:scale-90 aria-pressed:bg-accent-soft"
    >
      <span aria-hidden="true">{emoji}</span>
    </button>
  );
}

/** The quick emoji and "+" for more. */
export function ReactionPicker({
  own,
  mine,
  onToggle,
  onClose,
}: {
  own: boolean;
  mine: readonly ReactionEmoji[];
  onToggle: (emoji: ReactionEmoji) => void;
  onClose: () => void;
}): React.JSX.Element {
  const [more, setMore] = useState(false);
  const moreRef = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (more) moreRef.current?.querySelector('button')?.focus();
  }, [more]);
  const pick = (emoji: ReactionEmoji): void => {
    onToggle(emoji);
    onClose();
  };
  return (
    <Popover label={REACTION_TEXT.toolbar} own={own} onClose={onClose}>
      <div className="flex flex-wrap items-center gap-1">
        {REACTION_EMOJIS.map((emoji) => (
          <EmojiButton key={emoji} emoji={emoji} on={mine.includes(emoji)} onPick={pick} />
        ))}
        <button
          type="button"
          aria-label={REACTION_TEXT.more}
          aria-expanded={more}
          onClick={() => {
            setMore((v) => !v);
          }}
          className="size-9 cursor-pointer rounded-full text-lg text-ink-muted hover:bg-surface-sunken aria-expanded:bg-surface-sunken"
        >
          <span aria-hidden="true">+</span>
        </button>
      </div>
      {more && (
        <div
          ref={moreRef}
          className="mt-1 grid max-h-48 w-[18.5rem] max-w-full grid-cols-[repeat(auto-fill,2.25rem)] gap-1 overflow-y-auto border-t border-line pt-1"
        >
          {MORE_REACTIONS.map((emoji) => (
            <EmojiButton key={emoji} emoji={emoji} on={mine.includes(emoji)} onPick={pick} />
          ))}
        </div>
      )}
    </Popover>
  );
}

/** The ⋯ menu: Reply, and for other people's messages Report and Block. */
export function MessageMenu({
  own,
  nick,
  onReply,
  onReport,
  onBlock,
  onClose,
}: {
  own: boolean;
  nick: string;
  onReply?: () => void;
  onReport?: () => void;
  onBlock?: () => void;
  onClose: () => void;
}): React.JSX.Element {
  const item =
    'min-h-9 w-full cursor-pointer rounded-xl px-3 text-left text-sm font-medium hover:bg-surface-sunken';
  const run = (fn: () => void) => () => {
    onClose();
    fn();
  };
  return (
    <Popover label={MESSAGE_MENU_TEXT.label} own={own} onClose={onClose}>
      <div className="grid min-w-36">
        {onReply !== undefined && (
          <button type="button" onClick={run(onReply)} className={`${item} text-ink`}>
            {REPLY_TEXT.reply}
          </button>
        )}
        {onReport !== undefined && (
          <button type="button" onClick={run(onReport)} className={`${item} text-ink`}>
            {MESSAGE_MENU_TEXT.report}
          </button>
        )}
        {onBlock !== undefined && (
          <button type="button" onClick={run(onBlock)} className={`${item} text-danger`}>
            {MESSAGE_MENU_TEXT.block(nick)}
          </button>
        )}
      </div>
    </Popover>
  );
}

/** The quoted original at the top of a reply. Blocked or not loaded: a neutral line, never the text. */
export function ReplyQuote({
  original,
  own,
  onShow,
}: {
  original: ChatMessage | undefined;
  own: boolean;
  onShow: (id: string) => void;
}): React.JSX.Element {
  const box = `mb-1 block w-full rounded-md border-l-2 px-2 py-1 text-left text-xs ${
    own ? 'border-on-accent-muted bg-ink/10 text-on-accent-muted' : 'border-accent-ink bg-surface/60 text-bubble-meta'
  }`;
  if (original === undefined || original.nick === null) {
    return <span className={`${box} italic`}>{REPLY_TEXT.missing}</span>;
  }
  const who = original.isOwn ? 'You' : original.nick;
  const snippet = [...original.body].slice(0, 80).join('') + ([...original.body].length > 80 ? '…' : '');
  return (
    <button
      type="button"
      aria-label={`${REPLY_TEXT.quoteFrom(who)}: ${snippet}. ${REPLY_TEXT.showOriginal(who)}`}
      onClick={() => {
        onShow(original.id);
      }}
      className={`${box} cursor-pointer`}
    >
      <span className="block font-semibold">{who}</span>
      <span className="line-clamp-2 [overflow-wrap:anywhere]">{snippet}</span>
    </button>
  );
}
