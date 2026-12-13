import { useEffect, useRef } from 'react';
import type { ReactionMap } from '../state/room';
import { REACTION_TEXT, REPLY_TEXT } from '../ui/text';
import { REACTION_EMOJIS, type ChatMessage, type ReactionEmoji } from '../xmpp';

/** Counts per emoji for one message, skipping blocked people and empty (removed) sets. */
export function countReactions(
  byNick: ReadonlyMap<string, { emojis: readonly ReactionEmoji[] }> | undefined,
  selfNick: string | null,
  isBlocked: (nick: string) => boolean,
): { emoji: ReactionEmoji; count: number; mine: boolean }[] {
  if (byNick === undefined) return [];
  return REACTION_EMOJIS.flatMap((emoji) => {
    let count = 0;
    let mine = false;
    for (const [nick, r] of byNick) {
      if (!r.emojis.includes(emoji)) continue;
      if (nick === selfNick) mine = true;
      else if (isBlocked(nick)) continue;
      count += 1;
    }
    return count === 0 ? [] : [{ emoji, count, mine }];
  });
}

/** Our current set on one message, as last echoed by the room. */
export function myReactions(reactions: ReactionMap, messageId: string, selfNick: string | null): ReactionEmoji[] {
  if (selfNick === null) return [];
  return [...(reactions.get(messageId)?.get(selfNick)?.emojis ?? [])];
}

export function ReactionChips({
  counts,
  own,
  onToggle,
}: {
  counts: { emoji: ReactionEmoji; count: number; mine: boolean }[];
  own: boolean;
  onToggle: (emoji: ReactionEmoji) => void;
}): React.JSX.Element | null {
  if (counts.length === 0) return null;
  return (
    <div className={`mt-1 flex flex-wrap gap-1 ${own ? 'justify-end' : 'justify-start'}`}>
      {counts.map(({ emoji, count, mine }) => (
        <button
          key={emoji}
          type="button"
          aria-pressed={mine}
          aria-label={REACTION_TEXT.chip(emoji, count, mine)}
          onClick={() => {
            onToggle(emoji);
          }}
          className="inline-flex min-h-7 cursor-pointer items-center gap-1 rounded-full border border-line bg-surface px-2 text-xs tabular-nums text-ink transition-colors duration-150 hover:bg-surface-sunken aria-pressed:border-accent-ink aria-pressed:bg-accent-soft"
        >
          <span aria-hidden="true">{emoji}</span>
          <span aria-hidden="true">{count}</span>
        </button>
      ))}
    </div>
  );
}

/** The emoji row and Reply, opened from a message's react button. Escape closes it. */
export function ReactionToolbar({
  own,
  mine,
  onToggle,
  onReply,
  onClose,
}: {
  own: boolean;
  mine: readonly ReactionEmoji[];
  onToggle: (emoji: ReactionEmoji) => void;
  onReply?: () => void;
  onClose: () => void;
}): React.JSX.Element {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    ref.current?.querySelector('button')?.focus();
  }, []);
  return (
    <div
      ref={ref}
      role="group"
      aria-label={REACTION_TEXT.toolbar}
      onKeyDown={(e) => {
        if (e.key === 'Escape') {
          e.stopPropagation();
          onClose();
        }
      }}
      className={`mt-1 flex flex-wrap items-center gap-1 rounded-full border border-line bg-surface p-1 shadow-card animate-dialog-in ${
        own ? 'self-end' : 'self-start'
      }`}
    >
      {REACTION_EMOJIS.map((emoji) => {
        const on = mine.includes(emoji);
        return (
          <button
            key={emoji}
            type="button"
            aria-pressed={on}
            aria-label={on ? REACTION_TEXT.remove(emoji) : REACTION_TEXT.add(emoji)}
            onClick={() => {
              onToggle(emoji);
              onClose();
            }}
            className="size-9 cursor-pointer rounded-full text-lg transition-transform duration-150 ease-snappy hover:bg-surface-sunken active:scale-90 aria-pressed:bg-accent-soft"
          >
            <span aria-hidden="true">{emoji}</span>
          </button>
        );
      })}
      {onReply !== undefined && (
        <button
          type="button"
          onClick={() => {
            onReply();
            onClose();
          }}
          className="min-h-9 cursor-pointer rounded-full px-3 text-sm font-medium text-accent-ink hover:bg-surface-sunken"
        >
          {REPLY_TEXT.reply}
        </button>
      )}
    </div>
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
