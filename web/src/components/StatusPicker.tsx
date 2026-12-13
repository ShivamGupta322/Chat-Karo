import { useId, useState, type FormEvent } from 'react';
import { STATUS_TEXT } from '../ui/text';
import { MAX_STATUS_LENGTH } from '../xmpp';

/** Sets the short status shown next to the user's name (ADR-032). `status` is what the room shows now. */
export function StatusPicker({
  status,
  onChange,
}: {
  status: string | null;
  onChange: (status: string | null) => void;
}): React.JSX.Element {
  const inputId = useId();
  const [draft, setDraft] = useState('');

  const onSubmit = (e: FormEvent): void => {
    e.preventDefault();
    if (draft.trim() === '') return;
    onChange(draft);
    setDraft('');
  };

  return (
    <section
      aria-labelledby={`${inputId}-h`}
      className="mt-3 grid gap-2 rounded-2xl border border-line bg-surface p-3 shadow-card sm:p-4"
    >
      <h2 id={`${inputId}-h`} className="m-0 text-sm font-semibold">
        {STATUS_TEXT.heading}
      </h2>
      <div className="flex flex-wrap gap-2">
        {STATUS_TEXT.presets.map((preset) => (
          <button
            key={preset}
            type="button"
            aria-pressed={preset === status}
            onClick={() => {
              // Pressing the current one again takes it off.
              onChange(preset === status ? null : preset);
            }}
            className="cursor-pointer rounded-full border border-field px-3 py-1 text-xs transition-colors duration-150 ease-snappy hover:bg-surface-sunken active:scale-[0.97] aria-pressed:border-accent aria-pressed:bg-accent aria-pressed:text-on-accent"
          >
            {preset}
          </button>
        ))}
      </div>
      <form onSubmit={onSubmit} className="flex min-w-0 gap-2">
        <label htmlFor={inputId} className="sr-only">
          {STATUS_TEXT.custom}
        </label>
        <input
          id={inputId}
          value={draft}
          maxLength={MAX_STATUS_LENGTH}
          placeholder={STATUS_TEXT.placeholder}
          autoComplete="off"
          onChange={(e) => {
            setDraft(e.target.value);
          }}
          className="w-full min-w-0 rounded-lg border border-field bg-surface px-3 py-1.5 text-base text-ink placeholder:text-ink-muted sm:text-sm"
        />
        <button
          type="submit"
          className="rounded-lg border border-field bg-surface px-3 py-1.5 text-sm hover:bg-surface-sunken"
        >
          {STATUS_TEXT.set}
        </button>
      </form>
      <p className="m-0 flex min-w-0 flex-wrap items-center gap-2 text-xs text-ink-muted">
        <span role="status" className="min-w-0 break-words">
          {status === null ? STATUS_TEXT.none : STATUS_TEXT.current(status)}
        </span>
        {status !== null && (
          <button
            type="button"
            onClick={() => {
              onChange(null);
            }}
            className="underline"
          >
            {STATUS_TEXT.clear}
          </button>
        )}
      </p>
    </section>
  );
}
