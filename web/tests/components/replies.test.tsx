import { fireEvent, render, screen, within } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { Composer } from '../../src/components/Composer';
import { countReactions } from '../../src/components/MessageExtras';
import { MessageList } from '../../src/components/MessageList';
import type { ReactionMap, TimelineItem } from '../../src/state/room';
import type { ChatMessage, ReactionEmoji } from '../../src/xmpp';

const msg = (id: string, nick: string, body: string, extra: Partial<ChatMessage> = {}): TimelineItem => ({
  kind: 'message',
  message: { id, roomJid: 'r@muc', nick, body, sentAt: 1_000, isHistory: false, isOwn: nick === 'me', ...extra },
});
const reactions = (entries: [string, string, ReactionEmoji[]][]): ReactionMap => {
  const m = new Map<string, Map<string, { emojis: readonly ReactionEmoji[]; at: number }>>();
  for (const [target, nick, emojis] of entries) {
    const by = m.get(target) ?? new Map<string, { emojis: readonly ReactionEmoji[]; at: number }>();
    by.set(nick, { emojis, at: 1 });
    m.set(target, by);
  }
  return m;
};

describe('countReactions (ADR-037)', () => {
  it('counts per emoji in palette order, marks mine, skips blocked people and removals', () => {
    const map = reactions([
      ['S1', 'bob', ['😂', '👍']],
      ['S1', 'me', ['👍']],
      ['S1', 'troll', ['👍', '❤️']],
      ['S1', 'carol', []],
    ]);
    expect(countReactions(map.get('S1'), 'me', (n) => n === 'troll')).toEqual([
      { emoji: '👍', count: 2, mine: true },
      { emoji: '😂', count: 1, mine: false },
    ]);
  });
});

describe('MessageList reactions and replies', () => {
  const items = [msg('S1', 'bob', 'Anyone at the library?'), msg('S2', 'carol', 'yes, 2nd floor', { replyTo: 'S1' }), msg('S3', 'carol', 'hm', { replyTo: 'GONE' })];

  it('shows chips with counts and toggles through them', () => {
    const onReact = vi.fn();
    render(
      <MessageList items={items} emptyText="" reactions={reactions([['S1', 'me', ['👍']]])} selfNick="me" onReact={onReact} />,
    );
    const chip = screen.getByRole('button', { name: /👍 1 reaction, including yours/ });
    expect(chip).toHaveAttribute('aria-pressed', 'true');
    fireEvent.click(chip);
    expect(onReact).toHaveBeenCalledWith(expect.objectContaining({ id: 'S1' }), '👍');
  });

  it('opens the toolbar from the react button: emoji, Reply, and Escape back to the button', () => {
    const onReact = vi.fn();
    const onReply = vi.fn();
    render(<MessageList items={items} emptyText="" selfNick="me" onReact={onReact} onReply={onReply} />);
    const open = screen.getByRole('button', { name: "React to or reply to bob's message" });
    fireEvent.click(open);
    const bar = screen.getByRole('group', { name: 'Reactions and reply' });
    fireEvent.click(within(bar).getByRole('button', { name: 'React with 😂' }));
    expect(onReact).toHaveBeenCalledWith(expect.objectContaining({ id: 'S1' }), '😂');
    expect(screen.queryByRole('group', { name: 'Reactions and reply' })).toBeNull();
    fireEvent.click(open);
    fireEvent.click(within(screen.getByRole('group')).getByRole('button', { name: 'Reply' }));
    expect(onReply).toHaveBeenCalledWith(expect.objectContaining({ id: 'S1' }));
    fireEvent.click(open);
    fireEvent.keyDown(screen.getByRole('group'), { key: 'Escape' });
    expect(screen.queryByRole('group')).toBeNull();
    expect(open).toHaveFocus();
  });

  it('quotes the original in a reply, or says it is not available', () => {
    render(<MessageList items={items} emptyText="" />);
    expect(screen.getByRole('button', { name: /Reply to bob: Anyone at the library\?/ })).toBeInTheDocument();
    expect(screen.getByText("The original message isn't available.")).toBeInTheDocument();
  });

  it('shows no reaction controls without onReact', () => {
    render(<MessageList items={items} emptyText="" />);
    expect(screen.queryByRole('button', { name: /React to or reply/ })).toBeNull();
  });
});

describe('Composer reply bar', () => {
  it('shows who is answered; × and Escape cancel', () => {
    const onCancel = vi.fn();
    render(
      <Composer disabled={false} onSend={() => ({ ok: true, id: 'x' })} replyingTo={{ nick: 'bob', body: 'hi there' }} onCancelReply={onCancel} />,
    );
    expect(screen.getByText('Replying to bob')).toBeInTheDocument();
    expect(screen.getByLabelText('Message')).toHaveFocus();
    fireEvent.keyDown(screen.getByLabelText('Message'), { key: 'Escape' });
    fireEvent.click(screen.getByRole('button', { name: 'Cancel reply' }));
    expect(onCancel).toHaveBeenCalledTimes(2);
  });

  it('shows an error from outside, such as a refused reaction', () => {
    render(<Composer disabled={false} onSend={() => ({ ok: true, id: 'x' })} actionError="Slow down" />);
    expect(screen.getByRole('alert')).toHaveTextContent('Slow down');
  });
});
