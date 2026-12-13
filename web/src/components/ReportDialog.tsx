import { useEffect, useId, useRef, useState, type FormEvent } from 'react';
import { REPORT_REASONS, type ReportReason, type ReportResult } from '../api';
import { MODERATION_TEXT } from '../ui/text';

const BUTTON =
  'rounded-lg border bg-surface px-3 py-2 text-sm font-medium hover:bg-surface-sunken disabled:opacity-50';

/** What can be done about a message: report it, or block the person. Focus behaves as in ConfirmDialog. */
export function ReportDialog({
  nick,
  onReport,
  onBlock,
  onClose,
}: {
  nick: string;
  onReport: (reason: ReportReason) => Promise<ReportResult>;
  onBlock: () => void;
  onClose: () => void;
}): React.JSX.Element {
  const id = useId();
  const boxRef = useRef<HTMLDivElement>(null);
  const closeRef = useRef<HTMLButtonElement>(null);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  const [reason, setReason] = useState<ReportReason | null>(null);
  const [state, setState] = useState<'idle' | 'sending' | ReportResult>('idle');

  useEffect(() => {
    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    closeRef.current?.focus();
    const onKeyDown = (e: KeyboardEvent): void => {
      if (e.key === 'Escape') {
        e.preventDefault();
        onCloseRef.current();
        return;
      }
      if (e.key !== 'Tab' || !boxRef.current) return;
      const all = [
        ...boxRef.current.querySelectorAll<HTMLElement>('button:not(:disabled), input:not(:disabled)'),
      ];
      const first = all[0];
      const last = all.at(-1);
      const active = document.activeElement;
      const inside = boxRef.current.contains(active);
      if (e.shiftKey ? active === first || !inside : active === last || !inside) {
        e.preventDefault();
        (e.shiftKey ? last : first)?.focus();
      }
    };
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('keydown', onKeyDown);
      if (opener?.isConnected === true) opener.focus();
    };
  }, []);

  const onSubmit = (e: FormEvent): void => {
    e.preventDefault();
    if (reason === null || state === 'sending' || state === 'ok') return;
    setState('sending');
    void onReport(reason).then(setState);
  };
  const sent = state === 'ok';

  return (
    <div
      className="fixed inset-0 z-20 grid place-items-center overflow-y-auto bg-scrim p-4 animate-fade-in"
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <div
        ref={boxRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby={`${id}-h`}
        className="grid w-full max-w-sm gap-4 rounded-2xl border border-line bg-surface p-5 shadow-card animate-dialog-in"
      >
        <h2 id={`${id}-h`} className="m-0 text-base font-semibold [overflow-wrap:anywhere]">
          {MODERATION_TEXT.dialogTitle(nick)}
        </h2>
        <form onSubmit={onSubmit} className="grid gap-3">
          <fieldset disabled={state === 'sending' || sent} className="m-0 grid gap-2 border-0 p-0">
            <legend className="mb-1 p-0 text-sm text-ink-muted">{MODERATION_TEXT.reportWhy}</legend>
            {REPORT_REASONS.map((r) => (
              <label key={r} className="flex items-center gap-2 text-sm">
                <input
                  type="radio"
                  name={`${id}-reason`}
                  value={r}
                  checked={reason === r}
                  onChange={() => {
                    setReason(r);
                  }}
                />
                {MODERATION_TEXT.reasons[r]}
              </label>
            ))}
          </fieldset>
          <p role="status" className="m-0 min-h-5 text-sm">
            {state === 'ok' || state === 'too-many' || state === 'failed'
              ? MODERATION_TEXT.results[state]
              : null}
          </p>
          <button
            type="submit"
            disabled={reason === null || state === 'sending' || sent}
            className={`${BUTTON} border-field text-ink`}
          >
            {MODERATION_TEXT.report}
          </button>
        </form>
        <div className="flex flex-wrap justify-end gap-2 border-t border-line pt-4">
          <button type="button" onClick={onBlock} className={`${BUTTON} border-danger text-danger`}>
            {MODERATION_TEXT.block(nick)}
          </button>
          <button
            ref={closeRef}
            type="button"
            onClick={onClose}
            className={`${BUTTON} border-field text-ink`}
          >
            {MODERATION_TEXT.close}
          </button>
        </div>
      </div>
    </div>
  );
}
