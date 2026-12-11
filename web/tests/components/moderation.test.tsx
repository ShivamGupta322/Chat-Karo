import { act, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import type { ReportReason, ReportResult } from '../../src/api';
import { BlockedList } from '../../src/components/BlockedList';
import { OccupantList } from '../../src/components/OccupantList';
import { ReportDialog } from '../../src/components/ReportDialog';

function dialog(answer: ReportResult) {
  const onReport = vi.fn<(r: ReportReason) => Promise<ReportResult>>(() => Promise.resolve(answer));
  const onBlock = vi.fn();
  const onClose = vi.fn();
  const r = render(<ReportDialog nick="bob" onReport={onReport} onBlock={onBlock} onClose={onClose} />);
  return { ...r, onReport, onBlock, onClose, user: userEvent.setup({ delay: null }) };
}

describe('ReportDialog', () => {
  it('needs a reason, sends it once, and says so', async () => {
    const { onReport, user } = dialog('ok');
    const send = screen.getByRole('button', { name: 'Send report' });
    expect(send).toBeDisabled();
    await user.click(screen.getByLabelText('Spam'));
    await user.click(send);
    expect(await screen.findByText(/the report was sent/)).toBeInTheDocument();
    await user.click(send);
    expect(onReport.mock.calls).toEqual([['spam']]);
  });

  it('can be sent again after a failure', async () => {
    const { onReport, user } = dialog('failed');
    await user.click(screen.getByLabelText('Something else'));
    await user.click(screen.getByRole('button', { name: 'Send report' }));
    expect(await screen.findByText(/Couldn't send/)).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Send report' }));
    expect(onReport).toHaveBeenCalledTimes(2);
  });

  it('starts on Close, keeps Tab inside, and closes with Escape', async () => {
    const { onBlock, onClose, user } = dialog('ok');
    const close = screen.getByRole('button', { name: 'Close' });
    expect(close).toHaveFocus();
    await user.tab();
    expect(screen.getByRole('dialog')).toContainElement(document.activeElement as HTMLElement);
    await user.keyboard('{Escape}');
    expect(onClose).toHaveBeenCalledTimes(1);
    await user.click(screen.getByRole('button', { name: 'Block bob' }));
    expect(onBlock).toHaveBeenCalledTimes(1);
  });

  it('closing while a report is on its way is fine', async () => {
    const { unmount, user } = dialog('ok');
    await user.click(screen.getByLabelText('Spam'));
    screen.getByRole('button', { name: 'Send report' }).click();
    unmount();
    await act(() => Promise.resolve());
  });
});

describe('blocked people', () => {
  it('offers Block for others only; a blocked one shows no status', () => {
    const onBlock = vi.fn();
    render(
      <OccupantList
        occupants={['alice', 'bob', 'carol']}
        selfNick="alice"
        statuses={{ bob: 'rude words', carol: 'hi' }}
        isBlocked={(n) => n === 'bob'}
        onBlock={onBlock}
      />,
    );
    expect(screen.getAllByRole('button').map((b) => b.getAttribute('aria-label'))).toEqual(['Block carol']);
    expect(screen.queryByText('rude words')).toBeNull();
    expect(screen.getByText('Blocked')).toBeInTheDocument();
    screen.getByRole('button').click();
    expect(onBlock).toHaveBeenCalledWith('carol');
  });

  it('are listed with a way back', () => {
    const onUnblock = vi.fn();
    const { container, rerender } = render(<BlockedList blocked={[]} onUnblock={onUnblock} />);
    expect(container).toBeEmptyDOMElement();
    rerender(<BlockedList blocked={['bob']} onUnblock={onUnblock} />);
    expect(screen.getByText('Blocked people (1)')).toBeInTheDocument();
    screen.getByLabelText('Unblock bob').click();
    expect(onUnblock).toHaveBeenCalledWith('bob');
  });
});
