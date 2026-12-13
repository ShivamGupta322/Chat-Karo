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
  it('quick emoji first, then others by first use; who reacted; skips blocked people and removals', () => {
    const map = reactions([
      ['S1', 'bob', ['🔥', '😂', '👍']],
      ['S1', 'me', ['👍']],
      ['S1', 'troll', ['👍', '❤️']],
      ['S1', 'carol', []],
      ['S1', 'dan', ['🎉', '🔥']],
    ]);
    expect(countReactions(map.get('S1'), 'me', (n) => n === 'troll')).toEqual([
      { emoji: '👍', count: 2, mine: true, nicks: ['bob', 'me'] },
      { emoji: '😂', count: 1, mine: false, nicks: ['bob'] },
      { emoji: '🔥', count: 2, mine: false, nicks: ['bob', 'dan'] },
      { emoji: '🎉', count: 1, mine: false, nicks: ['dan'] },
    ]);
  });
});

describe('MessageList reactions and replies', () => {
  const items = [
    msg('S1', 'bob', 'Anyone at the library?'),
    msg('S2', 'carol', 'yes, 2nd floor', { replyTo: 'S1' }),
    msg('S3', 'carol', 'hm', { replyTo: 'GONE' }),
    msg('S4', 'me', 'on my way'),
  ];

  it('a chip shows who reacted, ours as "You", with a button to remove ours', () => {
    const onReact = vi.fn();
    render(
      <MessageList
        items={items}
        emptyText=""
        reactions={reactions([['S1', 'carol', ['👍']], ['S1', 'me', ['👍']]])}
        selfNick="me"
        onReact={onReact}
      />,
    );
    const chip = screen.getByRole('button', { name: /👍 2 reactions, including yours. Show who reacted/ });
    fireEvent.click(chip);
    const panel = screen.getByRole('group', { name: 'Who reacted with 👍' });
    expect(within(panel).getAllByRole('listitem').map((li) => li.textContent)).toEqual(['You', 'carol']);
    fireEvent.click(within(panel).getByRole('button', { name: 'Remove your 👍' }));
    expect(onReact).toHaveBeenCalledWith(expect.objectContaining({ id: 'S1' }), '👍');
    expect(screen.queryByRole('group', { name: /Who reacted/ })).toBeNull();
    expect(chip).toHaveFocus();
  });

  it('the react button: quick emoji, "+" for more, no Reply; Escape returns focus', () => {
    const onReact = vi.fn();
    render(<MessageList items={items} emptyText="" selfNick="me" onReact={onReact} onReply={vi.fn()} />);
    const open = screen.getByRole('button', { name: "React to bob's message" });
    fireEvent.click(open);
    let bar = screen.getByRole('group', { name: 'Reactions' });
    expect(within(bar).queryByRole('button', { name: 'Reply' })).toBeNull();
    fireEvent.click(within(bar).getByRole('button', { name: 'React with 😂' }));
    expect(onReact).toHaveBeenLastCalledWith(expect.objectContaining({ id: 'S1' }), '😂');
    expect(screen.queryByRole('group', { name: 'Reactions' })).toBeNull();
    fireEvent.click(open);
    bar = screen.getByRole('group', { name: 'Reactions' });
    fireEvent.click(within(bar).getByRole('button', { name: 'More reactions' }));
    fireEvent.click(within(bar).getByRole('button', { name: 'React with 🔥' }));
    expect(onReact).toHaveBeenLastCalledWith(expect.objectContaining({ id: 'S1' }), '🔥');
    fireEvent.click(open);
    fireEvent.keyDown(screen.getByRole('group', { name: 'Reactions' }), { key: 'Escape' });
    expect(screen.queryByRole('group')).toBeNull();
    expect(open).toHaveFocus();
  });

  it('the ⋯ menu: Reply, Report and Block for others; Reply only for our own', () => {
    const onReply = vi.fn();
    const onReport = vi.fn();
    const onBlock = vi.fn();
    render(
      <MessageList items={items} emptyText="" selfNick="me" onReply={onReply} onReport={onReport} onBlock={onBlock} />,
    );
    const more = screen.getByRole('button', { name: "More options for bob's message" });
    const pick = (name: string): void => {
      fireEvent.click(more);
      fireEvent.click(within(screen.getByRole('group', { name: 'Message options' })).getByRole('button', { name }));
    };
    pick('Reply');
    expect(onReply).toHaveBeenCalledWith(expect.objectContaining({ id: 'S1' }));
    pick('Report');
    expect(onReport).toHaveBeenCalledWith(expect.objectContaining({ id: 'S1' }));
    pick('Block bob');
    expect(onBlock).toHaveBeenCalledWith('bob');
    fireEvent.click(screen.getByRole('button', { name: 'More options for your message' }));
    const own = screen.getByRole('group', { name: 'Message options' });
    expect(within(own).getAllByRole('button').map((b) => b.textContent)).toEqual(['Reply']);
  });

  it('quotes the original in a reply, or says it is not available', () => {
    render(<MessageList items={items} emptyText="" />);
    expect(screen.getByRole('button', { name: /Reply to bob: Anyone at the library\?/ })).toBeInTheDocument();
    expect(screen.getByText("The original message isn't available.")).toBeInTheDocument();
  });

  it('shows no reaction or menu buttons without handlers', () => {
    render(<MessageList items={items} emptyText="" />);
    expect(screen.queryByRole('button', { name: /^React to/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /^More options/ })).toBeNull();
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
