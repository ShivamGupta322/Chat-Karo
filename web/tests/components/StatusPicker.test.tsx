import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import { OccupantList } from '../../src/components/OccupantList';
import { StatusPicker } from '../../src/components/StatusPicker';

describe('StatusPicker', () => {
  it('sets a preset, and pressing the current one takes it off', async () => {
    const user = userEvent.setup({ delay: null });
    const onChange = vi.fn();
    const { rerender } = render(<StatusPicker status={null} onChange={onChange} />);
    expect(screen.getByRole('status')).toHaveTextContent('No status set.');
    await user.click(screen.getByRole('button', { name: 'Just arrived' }));
    rerender(<StatusPicker status="Just arrived" onChange={onChange} />);
    const preset = screen.getByRole('button', { name: 'Just arrived' });
    expect(preset).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByRole('status')).toHaveTextContent('Everyone here sees: Just arrived');
    await user.click(preset);
    await user.click(screen.getByRole('button', { name: 'Clear status' }));
    expect(onChange.mock.calls).toEqual([['Just arrived'], [null], [null]]);
  });

  it('sends a custom status with Enter and empties the box; blank does nothing', async () => {
    const user = userEvent.setup({ delay: null });
    const onChange = vi.fn();
    render(<StatusPicker status={null} onChange={onChange} />);
    const box = screen.getByLabelText('Your own status');
    expect(box).toHaveAttribute('maxlength', '60');
    await user.type(box, '  {Enter}');
    expect(onChange).not.toHaveBeenCalled();
    await user.clear(box);
    await user.type(box, 'At the bar{Enter}');
    expect(onChange.mock.calls).toEqual([['At the bar']]);
    expect(box).toHaveValue('');
  });
});

describe('OccupantList statuses', () => {
  it('shows each status by its person, as text', () => {
    render(<OccupantList occupants={['alice', 'bob']} selfNick="alice" statuses={{ bob: '<b>hi</b>' }} />);
    const [alice, bob] = screen.getAllByRole('listitem');
    expect(bob).toHaveTextContent('<b>hi</b>');
    expect(alice).toHaveTextContent('alice (you)');
    expect(document.querySelector('b')).toBeNull();
  });
});
