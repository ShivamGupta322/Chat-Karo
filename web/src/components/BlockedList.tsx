import { MODERATION_TEXT } from '../ui/text';

/** Everyone blocked on this device, here or not, with a way back. Nothing when nobody is. */
export function BlockedList({
  blocked,
  onUnblock,
}: {
  blocked: readonly string[];
  onUnblock: (nick: string) => void;
}): React.JSX.Element | null {
  if (blocked.length === 0) return null;
  return (
    <details className="mt-3 rounded-2xl border border-line bg-surface p-3 text-sm shadow-card sm:p-4">
      <summary className="cursor-pointer font-semibold">
        {MODERATION_TEXT.blockedPeople(blocked.length)}
      </summary>
      <ul className="m-0 mt-2 grid list-none gap-2 p-0">
        {blocked.map((nick) => (
          <li key={nick} className="flex items-center justify-between gap-2">
            <span className="min-w-0 truncate">{nick}</span>
            <button
              type="button"
              aria-label={MODERATION_TEXT.unblock(nick)}
              onClick={() => {
                onUnblock(nick);
              }}
              className="text-xs underline"
            >
              {MODERATION_TEXT.unblockShort}
            </button>
          </li>
        ))}
      </ul>
    </details>
  );
}
