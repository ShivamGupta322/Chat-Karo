import { useEffect, useRef, useState, type FormEvent } from 'react';
import { describeSendError } from '../ui/text';
import { MAX_MESSAGE_LENGTH, type SendResult } from '../xmpp';

export interface ComposerProps {
  disabled: boolean;
  onSend: (body: string) => SendResult;
  /** Called when we start typing and when we stop (ADR-036): at most once per change of state. */
  onTyping?: (typing: boolean) => void;
  /** How long without a keystroke counts as stopped. */
  typingIdleMs?: number;
}

export const TYPING_IDLE_MS = 5_000;

export function Composer({
  disabled,
  onSend,
  onTyping,
  typingIdleMs = TYPING_IDLE_MS,
}: ComposerProps): React.JSX.Element {
  const [text, setText] = useState('');
  const [error, setError] = useState<string | null>(null);
  const remaining = MAX_MESSAGE_LENGTH - [...text].length;

  // Typing is signalled from event handlers only, so a re-render never sends anything.
  const typing = useRef(false);
  const idleTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const onTypingRef = useRef(onTyping);
  onTypingRef.current = onTyping;

  const stopTyping = (): void => {
    if (idleTimer.current !== null) clearTimeout(idleTimer.current);
    idleTimer.current = null;
    if (!typing.current) return;
    typing.current = false;
    onTypingRef.current?.(false);
  };

  const noteKeystroke = (value: string): void => {
    if (value.trim() === '') {
      stopTyping();
      return;
    }
    if (!typing.current) {
      typing.current = true;
      onTypingRef.current?.(true);
    }
    if (idleTimer.current !== null) clearTimeout(idleTimer.current);
    idleTimer.current = setTimeout(stopTyping, typingIdleMs);
  };

  // Disabled (left, muted, offline) or gone: no longer typing anywhere.
  useEffect(() => {
    if (disabled) stopTyping();
  }, [disabled]); // stopTyping only touches refs
  useEffect(() => stopTyping, []); // unmount only

  const handle = (e: FormEvent): void => {
    e.preventDefault();
    if (disabled) return;
    const res = onSend(text);
    if (res.ok) {
      setText('');
      setError(null);
      stopTyping(); // the client already told the room; this only resets our side
    } else {
      setError(describeSendError(res.error));
    }
  };

  return (
    <form onSubmit={handle} className="grid gap-1" aria-label="Send a message">
      <div className="flex items-center gap-2">
        <label htmlFor="composer-input" className="sr-only">
          Message
        </label>
        <input
          id="composer-input"
          className="min-w-0 flex-1 min-h-11 rounded-full border border-field bg-surface px-4 py-2 text-ink disabled:bg-surface-sunken"
          placeholder="Message the room…"
          value={text}
          disabled={disabled}
          autoComplete="off"
          onChange={(e) => {
            setText(e.target.value);
            if (!disabled) noteKeystroke(e.target.value);
          }}
        />
        <button
          type="submit"
          disabled={disabled}
          className="inline-flex shrink-0 items-center gap-2 min-h-11 cursor-pointer rounded-full bg-accent px-4 py-2 font-medium text-on-accent transition-[background-color,transform] duration-150 ease-snappy hover:bg-accent-strong active:scale-[0.97] disabled:cursor-default disabled:opacity-50"
        >
          <svg
            viewBox="0 0 24 24"
            className="size-4"
            fill="none"
            stroke="currentColor"
            strokeWidth="2"
            strokeLinecap="round"
            strokeLinejoin="round"
            aria-hidden="true"
          >
            <path d="M22 2 11 13" />
            <path d="M22 2 15 22l-4-9-9-4 20-7z" />
          </svg>
          <span className="sr-only sm:not-sr-only">Send</span>
        </button>
      </div>
      {remaining < 200 && <p className="m-0 text-xs text-ink-muted tabular-nums">{remaining} characters left</p>}
      {error !== null && (
        <p role="alert" className="m-0 text-sm text-danger">
          {error}
        </p>
      )}
    </form>
  );
}
