import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState } from 'react';
import { describe, expect, it, vi } from 'vitest';
import { AreaPanel } from '../../src/components/AreaPanel';
import { RangePicker } from '../../src/components/RangePicker';
import type { AreaRange, AreaState } from '../../src/geo';

describe('RangePicker', () => {
  it('is a named group of three radios with the current range checked', () => {
    render(<RangePicker range="neighbourhood" onChange={() => undefined} />);
    expect(screen.getByRole('group', { name: 'Chat with people within' })).toBeInTheDocument();
    const radios = screen.getAllByRole('radio');
    expect(radios.map((r) => (r as HTMLInputElement).value)).toEqual(['block', 'neighbourhood', 'area']);
    expect(radios.map((r) => (r as HTMLInputElement).checked)).toEqual([false, true, false]);
    expect(screen.getByRole('radio', { name: /Neighborhood.*about 1 km/ })).toBeChecked();
  });

  it('reports a click on another range, not on the current one', async () => {
    const user = userEvent.setup({ delay: null });
    const onChange = vi.fn();
    render(<RangePicker range="block" onChange={onChange} />);
    await user.click(screen.getByRole('radio', { name: /Block/ }));
    expect(onChange).not.toHaveBeenCalled();
    await user.click(screen.getByRole('radio', { name: /^Area/ }));
    expect(onChange.mock.calls).toEqual([['area']]);
  });

  it('is one tab stop, changed with the arrow keys', async () => {
    const user = userEvent.setup({ delay: null });
    function Flow(): React.JSX.Element {
      const [range, setRange] = useState<AreaRange>('block');
      return <RangePicker range={range} onChange={setRange} />;
    }
    render(<Flow />);
    await user.tab();
    expect(screen.getByRole('radio', { name: /Block/ })).toHaveFocus();
    await user.keyboard('{ArrowRight}');
    expect(screen.getByRole('radio', { name: /Neighborhood/ })).toBeChecked();
    await user.tab();
    expect(document.body).toHaveFocus();
  });
});

describe('AreaPanel range picker', () => {
  it.each<[AreaState['status'], number]>([
    ['idle', 3],
    ['denied', 3],
    ['unsupported', 0],
    ['insecure-context', 0],
  ])('%s shows %i radios', (status, count) => {
    render(
      <AreaPanel
        area={{ status } as AreaState}
        assignment={{ status: 'none', room: null }}
        entered={null}
        range="block"
        onRangeChange={() => undefined}
        onShare={() => undefined}
        onSwitchArea={() => undefined}
        onRetryAssign={() => undefined}
      />,
    );
    expect(screen.queryAllByRole('radio')).toHaveLength(count);
  });
});
