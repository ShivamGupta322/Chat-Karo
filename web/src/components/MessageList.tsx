import { useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from 'react';
import type { ReactionMap, TimelineItem } from '../state/room';
import { HISTORY_TEXT, MESSAGE_MENU_TEXT, REACTION_TEXT } from '../ui/text';
import type { ChatMessage, ReactionEmoji } from '../xmpp';
import {
  MessageMenu,
  ReactionChips,
  ReactionPicker,
  ReactorsPanel,
  ReplyQuote,
  countReactions,
  myReactions,
} from './MessageExtras';
import { nextScrollTop, type ScrollSnapshot } from './scrollAnchor';
import { toTimelineRows, type TimelineRow } from './timelineRows';

export interface MessageListProps {
  items: TimelineItem[];
  emptyText: string;
  /** True while history is loading; exposed to assistive tech as aria-busy. */
  busy?: boolean;
  /** null/undefined = "Load earlier" not offered */
  earlier?: { status: 'idle' | 'loading' | 'failed'; onLoad: () => void } | null;
  /** Menu items for other people's messages: Report opens the report dialog, Block blocks at once. */
  onReport?: (message: ChatMessage) => void;
  onBlock?: (nick: string) => void;
  /** Reactions and replies (ADR-037). Without onReact no reaction controls are shown. */
  reactions?: ReactionMap;
  selfNick?: string | null;
  isBlocked?: (nick: string) => boolean;
  onReact?: (message: ChatMessage, emoji: ReactionEmoji) => void;
  onReply?: (message: ChatMessage) => void;
}

interface RowExtras {
  reactions: ReactionMap;
  selfNick: string | null;
  isBlocked: (nick: string) => boolean;
  onReact?: (message: ChatMessage, emoji: ReactionEmoji) => void;
  onReply?: (message: ChatMessage) => void;
  onReport?: (message: ChatMessage) => void;
  onBlock?: (nick: string) => void;
  byId: ReadonlyMap<string, ChatMessage>;
  onShow: (id: string) => void;
}

type Panel = null | { kind: 'react' } | { kind: 'menu' } | { kind: 'who'; emoji: ReactionEmoji };
const samePanel = (a: Panel, b: Panel): boolean =>
  a?.kind === b?.kind && (a?.kind !== 'who' || (b?.kind === 'who' && a.emoji === b.emoji));

const NO_REACTIONS: ReactionMap = new Map();
const NEVER_BLOCKED = (): boolean => false;

const NEAR_BOTTOM_PX = 80;


/** Bubbles in a run from one sender read as one stack: the corners on the sender's side stay tight. */
function bubbleCorners(own: boolean, continuation: boolean): string {
  if (own) return continuation ? 'rounded-r-md' : 'rounded-br-md';
  return continuation ? 'rounded-l-md' : 'rounded-bl-md';
}

function time(ms: number): string {
  return new Date(ms).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
}

function MessageRow({
  row,
  extras,
}: {
  row: Extract<TimelineRow, { kind: 'message' }>;
  extras: RowExtras;
}): React.JSX.Element {
  const m = row.message;
  const own = m.isOwn;
  const who = own ? 'You' : (m.nick ?? '');
  const hhmm = time(m.sentAt);
  const [panel, setPanel] = useState<Panel>(null);
  const opener = useRef<HTMLElement | null>(null);
  const { onReact, onReply, onReport, onBlock } = extras;
  const counts = countReactions(extras.reactions.get(m.id), extras.selfNick, extras.isBlocked);
  const toggle = (emoji: ReactionEmoji): void => {
    onReact?.(m, emoji);
  };
  const open = (next: Exclude<Panel, null>, el: HTMLElement): void => {
    opener.current = el;
    setPanel((cur) => (samePanel(cur, next) ? null : next));
  };
  const close = (): void => {
    setPanel(null);
    if (opener.current?.isConnected === true) opener.current.focus();
  };
  const nick = m.nick;
  const other = !own && nick !== null;
  const menu = {
    reply: onReply === undefined ? undefined : () => onReply(m),
    report: other && onReport !== undefined ? () => onReport(m) : undefined,
    block: other && onBlock !== undefined ? () => onBlock(nick) : undefined,
  };
  const hasMenu = nick !== null && (menu.reply ?? menu.report ?? menu.block) !== undefined;
  const whoItem = panel?.kind === 'who' ? counts.find((c) => c.emoji === panel.emoji) : undefined;
  const iconButton =
    'size-9 shrink-0 cursor-pointer rounded-full text-ink-muted transition-colors duration-150 hover:bg-surface-sunken aria-expanded:bg-surface-sunken sm:size-7';
  return (
    <li
      data-row-key={row.key}
      data-kind="message"
      data-own={own ? 'true' : 'false'}
      data-continuation={row.continuation ? 'true' : 'false'}
      title={new Date(m.sentAt).toLocaleString()}
      className={`flex animate-message-in ${own ? 'justify-end' : 'justify-start'} ${row.continuation ? '' : 'mt-2 first:mt-0'}`}
    >
      <div className={`flex min-w-0 max-w-[85%] flex-col sm:max-w-[75%] ${own ? 'items-end' : 'items-start'}`}>
        <div
          className={`max-w-full rounded-2xl px-3 py-2 leading-snug ${
            own ? 'bg-accent text-on-accent shadow-sm' : 'bg-surface-sunken text-ink'
          } ${bubbleCorners(own, row.continuation)}`}
        >
          {row.continuation ? (
            <span className="sr-only">
              {who}, {hhmm}:{' '}
            </span>
          ) : (
            <p
              className={`m-0 flex items-baseline gap-2 text-xs ${
                own ? 'text-on-accent-muted' : 'text-bubble-meta'
              }`}
            >
              <span className="font-semibold">{who}</span>
              <time className="tabular-nums" dateTime={new Date(m.sentAt).toISOString()}>{hhmm}</time>
            </p>
          )}
          {m.replyTo !== undefined && (
            <ReplyQuote original={extras.byId.get(m.replyTo)} own={own} onShow={extras.onShow} />
          )}
          <p className="m-0 whitespace-pre-wrap [overflow-wrap:anywhere]">{m.body}</p>
        </div>
        <div
          onClick={(e) => {
            const chip = (e.target as HTMLElement).closest<HTMLElement>('button[data-emoji]');
            if (chip) opener.current = chip;
          }}
        >
          <ReactionChips
            counts={counts}
            own={own}
            openEmoji={whoItem?.emoji ?? null}
            onOpen={(emoji) => {
              setPanel((cur) => (cur?.kind === 'who' && cur.emoji === emoji ? null : { kind: 'who', emoji }));
            }}
          />
        </div>
        {whoItem !== undefined && (
          <ReactorsPanel
            item={whoItem}
            own={own}
            canReact={onReact !== undefined}
            selfNick={extras.selfNick}
            onToggle={toggle}
            onClose={close}
          />
        )}
        {panel?.kind === 'react' && onReact !== undefined && (
          <ReactionPicker
            own={own}
            mine={myReactions(extras.reactions, m.id, extras.selfNick)}
            onToggle={toggle}
            onClose={close}
          />
        )}
        {panel?.kind === 'menu' && nick !== null && (
          <MessageMenu
            own={own}
            nick={nick}
            onReply={menu.reply}
            onReport={menu.report}
            onBlock={menu.block}
            onClose={close}
          />
        )}
      </div>
      {nick !== null && (onReact !== undefined || hasMenu) && (
        <div className={`flex shrink-0 items-center self-start pt-1 ${own ? 'order-first mr-1' : 'ml-1'}`}>
          {onReact !== undefined && (
            <button
              type="button"
              aria-label={REACTION_TEXT.actions(who)}
              aria-expanded={panel?.kind === 'react'}
              onClick={(e) => {
                open({ kind: 'react' }, e.currentTarget);
              }}
              className={iconButton}
            >
              <svg viewBox="0 0 24 24" className="mx-auto size-4" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
                <circle cx="12" cy="12" r="9" />
                <path d="M8.5 14.5a4 4 0 0 0 7 0" />
                <path d="M9 9.5h.01M15 9.5h.01" />
              </svg>
            </button>
          )}
          {hasMenu && (
            <button
              type="button"
              aria-label={MESSAGE_MENU_TEXT.options(who)}
              aria-expanded={panel?.kind === 'menu'}
              onClick={(e) => {
                open({ kind: 'menu' }, e.currentTarget);
              }}
              className={iconButton}
            >
              <span aria-hidden="true">⋯</span>
            </button>
          )}
        </div>
      )}
    </li>
  );
}

/** The first row of the list and its offsetTop. Walks children: row keys may contain characters unsafe in selectors. */
function readFirst(list: HTMLOListElement): ScrollSnapshot {
  const first = list.children[0];
  if (!(first instanceof HTMLElement)) return { firstKey: null, firstTop: 0 };
  return { firstKey: first.getAttribute('data-row-key'), firstTop: first.offsetTop };
}

function topOfKey(list: HTMLOListElement, key: string): number | null {
  for (const child of Array.from(list.children)) {
    if (child instanceof HTMLElement && child.getAttribute('data-row-key') === key) {
      return child.offsetTop;
    }
  }
  return null;
}

export function MessageList({
  items,
  emptyText,
  busy,
  earlier,
  onReport,
  onBlock,
  reactions = NO_REACTIONS,
  selfNick = null,
  isBlocked = NEVER_BLOCKED,
  onReact,
  onReply,
}: MessageListProps): React.JSX.Element {
  const scrollRef = useRef<HTMLDivElement>(null);
  const listRef = useRef<HTMLOListElement>(null);
  const stick = useRef(true);
  const snap = useRef<ScrollSnapshot>({ firstKey: null, firstTop: 0 });
  const prevEarlierLoading = useRef(false);
  const buttonFocused = useRef(false);
  const hadBlock = useRef(false);
  const statusId = useId();
  const rows = toTimelineRows(items);
  // Only what this list shows: a reply to a hidden (blocked) message finds nothing and says so.
  const byId = useMemo(() => {
    const map = new Map<string, ChatMessage>();
    for (const item of items) if (item.kind === 'message') map.set(item.message.id, item.message);
    return map;
  }, [items]);
  const extras: RowExtras = {
    reactions,
    selfNick,
    isBlocked,
    onReact,
    onReply,
    onReport,
    onBlock,
    byId,
    onShow: (id) => {
      const list = listRef.current;
      if (!list) return;
      const li = Array.from(list.children).find(
        (c): c is HTMLElement => c instanceof HTMLElement && c.getAttribute('data-row-key') === `m-${id}`,
      );
      if (!li) return;
      li.scrollIntoView?.({ block: 'center', behavior: 'smooth' });
      li.classList.add('animate-area-flash');
      setTimeout(() => li.classList.remove('animate-area-flash'), 1200);
    },
  };
  const status = earlier?.status;
  const hasBlock = earlier !== null && earlier !== undefined;

  useEffect(() => {
    const el = scrollRef.current;
    if (!el) return;
    const onScroll = (): void => {
      stick.current = el.scrollHeight - el.scrollTop - el.clientHeight <= NEAR_BOTTOM_PX;
    };
    el.addEventListener('scroll', onScroll);
    return () => {
      el.removeEventListener('scroll', onScroll);
    };
  }, []);

  useLayoutEffect(() => {
    const scroller = scrollRef.current;
    const list = listRef.current;
    if (!scroller || !list) return;
    const now = readFirst(list);
    const prevKey = snap.current.firstKey;
    const next = nextScrollTop({
      prev: snap.current,
      firstKeyNow: now.firstKey,
      prevKeyTopNow: prevKey === null ? null : topOfKey(list, prevKey),
      earlierJustLoaded: prevEarlierLoading.current && status !== 'loading',
      stick: stick.current,
      scrollTop: scroller.scrollTop,
      scrollHeight: scroller.scrollHeight,
    });
    if (next !== null) scroller.scrollTop = next;
    snap.current = now;
    prevEarlierLoading.current = status === 'loading';
  }, [items, status]);

  // When the button goes away while it has focus, keep keyboard users in the message area.
  useLayoutEffect(() => {
    if (hadBlock.current && !hasBlock && buttonFocused.current) {
      listRef.current?.focus({ preventScroll: true });
      buttonFocused.current = false;
    }
    hadBlock.current = hasBlock;
  }, [hasBlock]);

  const label =
    status === 'loading'
      ? HISTORY_TEXT.loadingEarlier
      : status === 'failed'
        ? HISTORY_TEXT.retry
        : HISTORY_TEXT.loadEarlier;

  return (
    <div
      ref={scrollRef}
      className="relative h-[55dvh] overflow-y-auto p-3 sm:p-4 md:h-auto md:min-h-0 md:flex-1"
    >
      {hasBlock && (
        <div className="mb-2 flex flex-col items-center gap-1">
          <button
            type="button"
            aria-disabled={status === 'loading' ? 'true' : undefined}
            aria-describedby={status === 'failed' ? statusId : undefined}
            onFocus={() => {
              buttonFocused.current = true;
            }}
            onBlur={(e) => {
              // A blur caused by the button being removed must not forget that it had focus.
              if (e.currentTarget.isConnected) buttonFocused.current = false;
            }}
            onClick={() => {
              if (status === 'loading') return;
              if (listRef.current) snap.current = readFirst(listRef.current);
              earlier.onLoad();
            }}
            className="rounded-lg border border-field bg-surface px-3 py-1.5 text-sm hover:bg-surface-sunken aria-disabled:cursor-progress aria-disabled:text-ink-muted"
          >
            {label}
          </button>
          <p id={statusId} role="status" className="m-0 min-h-4 text-xs text-ink-muted">
            {status === 'failed' ? HISTORY_TEXT.earlierFailed : null}
          </p>
        </div>
      )}
      <ol
        ref={listRef}
        role="log"
        aria-live="polite"
        aria-label="Messages"
        aria-busy={busy || status === 'loading' ? 'true' : undefined}
        tabIndex={-1}
        className="m-0 grid list-none content-start gap-0.5 p-0"
      >
        {rows.length === 0 && emptyText !== '' && (
          <li className="text-center text-sm text-ink-muted">{emptyText}</li>
        )}
        {rows.map((row) => {
          if (row.kind === 'divider') {
            return (
              <li
                key={row.key}
                data-row-key={row.key}
                role="separator"
                aria-label="Earlier messages above"
                className="my-2 flex items-center gap-3 text-xs text-ink-muted"
              >
                <span aria-hidden="true" className="h-px flex-1 bg-line" />
                <span>
                  Earlier messages <span aria-hidden="true">↑</span>
                </span>
                <span aria-hidden="true" className="h-px flex-1 bg-line" />
              </li>
            );
          }
          if (row.kind === 'system') {
            return (
              <li
                key={row.key}
                data-row-key={row.key}
                data-kind="system"
                className="my-1 text-center text-xs text-ink-muted [overflow-wrap:anywhere]"
              >
                {row.text}
              </li>
            );
          }
          return <MessageRow key={row.key} row={row} extras={extras} />;
        })}
      </ol>
    </div>
  );
}
