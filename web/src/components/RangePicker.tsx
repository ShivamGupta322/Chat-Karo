import { useId } from 'react';
import { RANGES, type AreaRange } from '../geo';
import { RANGE_TEXT } from '../ui/text';

/**
 * How far the chat reaches (ADR-030). Native radios: one tab stop, arrow keys, announced as "1 of 3". Not a
 * drag slider on purpose: every value passed on the way would leave one room and join another.
 */
export function RangePicker({
  range,
  onChange,
}: {
  range: AreaRange;
  onChange: (range: AreaRange) => void;
}): React.JSX.Element {
  const name = useId();
  return (
    <fieldset className="m-0 min-w-0 border-0 p-0">
      <legend className="p-0 text-xs text-ink-muted">{RANGE_TEXT.legend}</legend>
      <div className="mt-1 grid grid-cols-3 gap-1 rounded-lg bg-surface-sunken p-1">
        {RANGES.map((r) => (
          <label
            key={r}
            className="relative grid min-w-0 cursor-pointer justify-items-center rounded-md px-1 py-1.5 text-center text-xs font-medium transition-colors duration-150 ease-snappy has-checked:bg-accent has-checked:text-on-accent has-checked:shadow-sm has-focus-visible:outline-2 has-focus-visible:outline-offset-2 has-focus-visible:outline-accent-ink sm:text-sm"
          >
            <input
              type="radio"
              className="sr-only"
              name={name}
              value={r}
              checked={r === range}
              onChange={() => {
                onChange(r);
              }}
            />
            <span>{RANGE_TEXT.name[r]}</span>
            <span className="text-xs font-normal">{RANGE_TEXT.size[r]}</span>
          </label>
        ))}
      </div>
    </fieldset>
  );
}
