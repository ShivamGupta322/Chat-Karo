import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState } from 'react';
import { describe, expect, it, vi } from 'vitest';
import { AreaPanel } from '../../src/components/AreaPanel';
import type { AreaState, RoomAssignment } from '../../src/geo';
import { AREA_TEXT } from '../../src/ui/text';

const CELL = { precision: 7, geohash: 'u4pruyd' } as const;
const ASSIGNED: RoomAssignment = {
  status: 'assigned',
  cell: CELL,
  room: { jid: 'r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost', cell: 'u4pruyd' },
};
const LOCATED: AreaState = { status: 'located', cell: CELL, source: 'device', pending: null, moved: false };

function panel(
  area: AreaState,
  extra: { devHint?: boolean; assignment?: RoomAssignment; entered?: string | null } = {},
) {
  const onShare = vi.fn();
  const onSwitchArea = vi.fn();
  const onRetryAssign = vi.fn();
  const {
    assignment = area.status === 'located' ? ASSIGNED : { status: 'none', room: null },
    entered = null,
    ...rest
  } = extra;
  render(
    <AreaPanel
      area={area}
      assignment={assignment}
      entered={entered}
      range="block"
      onRangeChange={() => undefined}
      onShare={onShare}
      onSwitchArea={onSwitchArea}
      onRetryAssign={onRetryAssign}
      {...rest}
    />,
  );
  return { onShare, onSwitchArea, onRetryAssign };
}

describe('AreaPanel', () => {
  it.each([
    [{ status: 'checking' }, AREA_TEXT.checking, null],
    [{ status: 'idle' }, AREA_TEXT.idle, AREA_TEXT.share],
    [{ status: 'requesting' }, AREA_TEXT.requesting, null],
    [{ status: 'denied' }, AREA_TEXT.denied, AREA_TEXT.tryAgain],
    [{ status: 'unavailable' }, AREA_TEXT.unavailable, AREA_TEXT.tryAgain],
    [{ status: 'timeout' }, AREA_TEXT.timeout, AREA_TEXT.tryAgain],
    [{ status: 'unsupported' }, AREA_TEXT.unsupported, null],
    [{ status: 'insecure-context' }, AREA_TEXT.insecure, null],
    [
      { status: 'located', cell: CELL, source: 'device', pending: null, moved: true },
      AREA_TEXT.moved,
      AREA_TEXT.switchArea,
    ],
  ] as const)('%j shows its message in a status region with the right action', (area, text, action) => {
    panel(area);
    expect(screen.getByRole('status')).toHaveTextContent(text);
    const buttons = screen.queryAllByRole('button');
    if (action === null) expect(buttons).toHaveLength(0);
    else {
      expect(buttons).toHaveLength(1);
      expect(buttons[0]).toHaveAccessibleName(action);
    }
  });

  it('gives every state its own message', () => {
    const texts = [
      AREA_TEXT.checking,
      AREA_TEXT.idle,
      AREA_TEXT.requesting,
      AREA_TEXT.denied,
      AREA_TEXT.unavailable,
      AREA_TEXT.timeout,
      AREA_TEXT.unsupported,
      AREA_TEXT.insecure,
      AREA_TEXT.moved,
    ];
    expect(new Set(texts).size).toBe(texts.length);
  });

  it('adds the test-location hint to the denied message only with devHint', () => {
    panel({ status: 'denied' });
    expect(screen.getByRole('status')).not.toHaveTextContent(AREA_TEXT.deniedDevHint);
  });

  it('shows the hint when devHint is set', () => {
    panel({ status: 'denied' }, { devHint: true });
    expect(screen.getByRole('status')).toHaveTextContent(AREA_TEXT.deniedDevHint);
  });

  it('shows the area code for a located device area, without a test badge', () => {
    panel({ status: 'located', cell: CELL, source: 'device', pending: null, moved: false });
    expect(screen.getByText('Area u4pruyd')).toBeInTheDocument();
    expect(screen.queryByText(AREA_TEXT.testSpotBadge)).toBeNull();
    expect(screen.queryAllByRole('button')).toHaveLength(0);
  });

  it('badges a test spot', () => {
    panel({ status: 'located', cell: CELL, source: 'dev-pin', pending: null, moved: false });
    expect(screen.getByText('Area u4pruyd')).toBeInTheDocument();
    expect(screen.getByText(AREA_TEXT.testSpotBadge)).toBeInTheDocument();
  });

  it('calls the right callback', async () => {
    const user = userEvent.setup({ delay: null });
    const { onShare } = panel({ status: 'idle' });
    await user.click(screen.getByRole('button', { name: AREA_TEXT.share }));
    expect(onShare).toHaveBeenCalledTimes(1);
  });

  it('"Switch to my new area" calls onSwitchArea', async () => {
    const user = userEvent.setup({ delay: null });
    const { onSwitchArea, onShare } = panel({
      status: 'located',
      cell: CELL,
      source: 'device',
      pending: null,
      moved: true,
    });
    await user.click(screen.getByRole('button', { name: AREA_TEXT.switchArea }));
    expect(onSwitchArea).toHaveBeenCalledTimes(1);
    expect(onShare).not.toHaveBeenCalled();
  });

  it('moves focus to the panel when the focused action unmounts', async () => {
    const user = userEvent.setup({ delay: null });
    function Flow(): React.JSX.Element {
      const [area, setArea] = useState<AreaState>({ status: 'idle' });
      return (
        <AreaPanel
          area={area}
          onShare={() => {
            setArea({ status: 'requesting' });
          }}
          assignment={{ status: 'none', room: null }}
          entered={null}
          range="block"
          onRangeChange={() => undefined}
          onSwitchArea={() => undefined}
          onRetryAssign={() => undefined}
        />
      );
    }
    render(<Flow />);
    await user.tab();
    expect(screen.getByRole('button', { name: AREA_TEXT.share })).toHaveFocus();
    await user.keyboard('{Enter}');
    expect(screen.queryByRole('button')).toBeNull();
    expect(screen.getByRole('region', { name: AREA_TEXT.heading })).toHaveFocus();
  });

  it('keeps focus on the button when "Share" turns into "Try again"', async () => {
    const user = userEvent.setup({ delay: null });
    function Flow(): React.JSX.Element {
      const [area, setArea] = useState<AreaState>({ status: 'idle' });
      return (
        <AreaPanel
          area={area}
          onShare={() => {
            setArea({ status: 'denied' });
          }}
          assignment={{ status: 'none', room: null }}
          entered={null}
          range="block"
          onRangeChange={() => undefined}
          onSwitchArea={() => undefined}
          onRetryAssign={() => undefined}
        />
      );
    }
    render(<Flow />);
    await user.tab();
    await user.keyboard('{Enter}');
    expect(screen.getByRole('button', { name: AREA_TEXT.tryAgain })).toHaveFocus();
  });

  describe('room assignment', () => {
    const failed = (
      reason: 'unavailable' | 'offline' | 'identity-invalid' | 'bad-response' | 'implausible-move',
    ): RoomAssignment => ({
      status: 'failed',
      cell: CELL,
      reason,
      room: null,
    });

    it.each([
      ['unavailable', AREA_TEXT.locateUnavailable],
      ['offline', AREA_TEXT.locateOffline],
      ['bad-response', AREA_TEXT.locateBadResponse],
    ] as const)('%s shows its text and the retry button', async (reason, text) => {
      const user = userEvent.setup({ delay: null });
      const { onRetryAssign, onShare, onSwitchArea } = panel(LOCATED, { assignment: failed(reason) });
      expect(screen.getByRole('status')).toHaveTextContent(text);
      await user.click(screen.getByRole('button', { name: 'Find my area chat' }));
      expect(onRetryAssign).toHaveBeenCalledTimes(1);
      expect(onShare).not.toHaveBeenCalled();
      expect(onSwitchArea).not.toHaveBeenCalled();
    });

    it('identity-invalid shows its text and no button', () => {
      panel(LOCATED, { assignment: failed('identity-invalid') });
      expect(screen.getByRole('status')).toHaveTextContent(AREA_TEXT.locateIdentityInvalid);
      expect(screen.queryAllByRole('button')).toHaveLength(0);
    });

    it('implausible-move shows the too-far text, in the status region, with no button', () => {
      panel(LOCATED, { assignment: failed('implausible-move') });
      expect(screen.getByRole('status')).toHaveTextContent(AREA_TEXT.locateTooFar);
      expect(screen.getByRole('status')).toHaveTextContent(
        "Nearby can't move you to this area yet. It's too far from your last area for the time that has passed. We'll try again automatically.",
      );
      expect(screen.queryAllByRole('button')).toHaveLength(0);
    });

    it('implausible-move takes precedence over "moved" and shows no raw cell or room', () => {
      panel({ ...LOCATED, moved: true }, { assignment: failed('implausible-move') });
      expect(screen.getByRole('status')).toHaveTextContent(AREA_TEXT.locateTooFar);
      expect(screen.queryByRole('button', { name: AREA_TEXT.switchArea })).toBeNull();
      expect(screen.getByRole('status').textContent).not.toMatch(/r_[a-z2-7]{26}|@muc/);
    });

    it('shows the assigning text for the area, with no button', () => {
      panel(LOCATED, { assignment: { status: 'assigning', cell: CELL, room: null } });
      expect(screen.getByRole('status')).toHaveTextContent('Finding the chat for Area u4pruyd…');
      expect(screen.queryAllByRole('button')).toHaveLength(0);
    });

    it('a failure takes precedence over "moved"', () => {
      panel({ ...LOCATED, moved: true }, { assignment: failed('unavailable') });
      expect(screen.getByRole('status')).toHaveTextContent(AREA_TEXT.locateUnavailable);
      expect(screen.queryByRole('button', { name: AREA_TEXT.switchArea })).toBeNull();
    });

    it('moved still shows when the room is assigned', () => {
      panel({ ...LOCATED, moved: true });
      expect(screen.getByRole('status')).toHaveTextContent(AREA_TEXT.moved);
    });

    it('moves focus to the panel when the focused retry button disappears', async () => {
      const user = userEvent.setup({ delay: null });
      function Flow(): React.JSX.Element {
        const [assignment, setAssignment] = useState<RoomAssignment>(failed('unavailable'));
        return (
          <AreaPanel
            area={LOCATED}
            assignment={assignment}
            entered={null}
            range="block"
            onRangeChange={() => undefined}
            onShare={() => undefined}
            onSwitchArea={() => undefined}
            onRetryAssign={() => {
              setAssignment({ status: 'assigning', cell: CELL, room: null });
            }}
          />
        );
      }
      render(<Flow />);
      await user.tab();
      expect(screen.getByRole('button', { name: AREA_TEXT.retryAssign })).toHaveFocus();
      await user.keyboard('{Enter}');
      expect(screen.queryByRole('button')).toBeNull();
      expect(screen.getByRole('region', { name: AREA_TEXT.heading })).toHaveFocus();
    });

    it('never renders a room address while assigned or failed', () => {
      panel(LOCATED);
      expect(document.body.textContent).not.toContain('@muc');
      expect(document.body.textContent).not.toMatch(/r_[a-z2-7]{26}/);
    });
  });

  describe('movement (ADR-024)', () => {
    const PENDING = { precision: 7, geohash: 'u4pruye' } as const;

    it('shows "Moving into" the pending area, inside the status region, with no button', () => {
      panel({ ...LOCATED, pending: PENDING });
      expect(screen.getByRole('status')).toHaveTextContent('Moving into Area u4pruye…');
      expect(screen.queryAllByRole('button')).toHaveLength(0);
    });

    it('shows "You entered" the area, inside the status region, with no button', () => {
      panel(LOCATED, { entered: 'u4pruye' });
      expect(screen.getByRole('status')).toHaveTextContent('You entered Area u4pruye.');
      expect(screen.queryAllByRole('button')).toHaveLength(0);
    });

    it('a coarse fix keeps the prompt with its button', () => {
      panel({ ...LOCATED, moved: true });
      expect(screen.getByRole('status')).toHaveTextContent(AREA_TEXT.moved);
      expect(screen.getByRole('button', { name: AREA_TEXT.switchArea })).toBeInTheDocument();
    });

    it('pending beats entered, and entered beats moved', () => {
      panel({ ...LOCATED, pending: PENDING, moved: true }, { entered: 'u4pruyf' });
      expect(screen.getByRole('status')).toHaveTextContent('Moving into Area u4pruye…');
      expect(screen.getByRole('status')).not.toHaveTextContent('You entered');
    });

    it('entered beats moved', () => {
      panel({ ...LOCATED, moved: true }, { entered: 'u4pruye' });
      expect(screen.getByRole('status')).toHaveTextContent('You entered Area u4pruye.');
      expect(screen.queryAllByRole('button')).toHaveLength(0);
    });

    it('assigning and failure beat pending and entered', () => {
      panel(
        { ...LOCATED, pending: PENDING },
        { entered: 'u4pruye', assignment: { status: 'assigning', cell: CELL, room: null } },
      );
      expect(screen.getByRole('status')).toHaveTextContent('Finding the chat for Area u4pruyd…');
    });
  });

  it('never renders an address or room name', () => {
    panel({ status: 'located', cell: CELL, source: 'dev-pin', pending: null, moved: true });
    expect(document.body.textContent).not.toContain('@muc');
    expect(document.body.textContent).not.toMatch(/r_[a-z2-7]{26}/);
  });
});

describe('AreaPanel place names', () => {
  const names = (geohash: string): readonly string[] =>
    geohash === 'u4pru' || geohash === 'u4pruyd' ? ['Central Library', 'Food Court'] : [];
  const show = (area: AreaState, entered: string | null = null): void => {
    render(
      <AreaPanel
        area={area}
        assignment={ASSIGNED}
        entered={entered}
        placeNames={names}
        range="block"
        onRangeChange={() => undefined}
        onShare={() => undefined}
        onSwitchArea={() => undefined}
        onRetryAssign={() => undefined}
      />,
    );
  };

  it('a block is called by its place', () => {
    show(LOCATED);
    expect(screen.getByText('Central Library')).toBeInTheDocument();
    expect(screen.getByText('Also here: Food Court')).toBeInTheDocument();
  });

  it('a wider range is "Around" it', () => {
    show({ ...LOCATED, cell: { precision: 5, geohash: 'u4pru' } });
    expect(screen.getByText('Around Central Library')).toBeInTheDocument();
  });

  it('announces names, and codes where no place is known', () => {
    show(LOCATED, 'u4pruyd');
    expect(screen.getByRole('status')).toHaveTextContent('You entered Central Library.');
  });

  it('a pending move to an unnamed cell shows its code', () => {
    show({ ...LOCATED, pending: { precision: 7, geohash: 'u4pruye' } });
    expect(screen.getByRole('status')).toHaveTextContent('Moving into Area u4pruye');
  });
});
