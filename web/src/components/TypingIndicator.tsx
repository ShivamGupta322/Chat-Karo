import { describeTyping } from '../ui/text';

/**
 * Who else is typing (ADR-036). Not a live region: a line that changes with every keystroke pause
 * would be announced over and over. The row always keeps its height, so the log above never jumps.
 */
export function TypingIndicator({ nicks }: { nicks: readonly string[] }): React.JSX.Element {
  const text = describeTyping(nicks);
  return (
    <p
      data-testid="typing-indicator"
      className="m-0 flex h-5 min-w-0 items-center gap-2 px-3 text-xs text-ink-muted sm:px-4"
    >
      {text !== null && (
        <>
          <span aria-hidden="true" className="inline-flex shrink-0 gap-0.5">
            <span className="size-1 rounded-full bg-ink-muted motion-safe:animate-typing-dot" />
            <span className="size-1 rounded-full bg-ink-muted motion-safe:animate-typing-dot [animation-delay:150ms]" />
            <span className="size-1 rounded-full bg-ink-muted motion-safe:animate-typing-dot [animation-delay:300ms]" />
          </span>
          <span className="truncate">{text}</span>
        </>
      )}
    </p>
  );
}
