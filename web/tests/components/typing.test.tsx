import { act, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { Composer } from '../../src/components/Composer';
import { TypingIndicator } from '../../src/components/TypingIndicator';
import { describeTyping } from '../../src/ui/text';
import type { SendResult } from '../../src/xmpp';

describe('describeTyping (ADR-036)', () => {
  it('names one or two people, never more', () => {
    expect(describeTyping([])).toBeNull();
    expect(describeTyping(['bob'])).toBe('bob is typing…');
    expect(describeTyping(['bob', 'carol'])).toBe('bob and carol are typing…');
    expect(describeTyping(['bob', 'carol', 'dave'])).toBe('Several people are typing…');
  });
});

describe('TypingIndicator', () => {
  it('keeps its row when nobody types, and is not a live region', () => {
    const { rerender } = render(<TypingIndicator nicks={[]} />);
    const row = screen.getByTestId('typing-indicator');
    expect(row).toHaveTextContent('');
    rerender(<TypingIndicator nicks={['bob']} />);
    expect(row).toHaveTextContent('bob is typing…');
    expect(row).not.toHaveAttribute('role');
    expect(row).not.toHaveAttribute('aria-live');
  });
});

describe('Composer typing signal', () => {
  beforeEach(() => {
    vi.useFakeTimers();
  });
  afterEach(() => {
    vi.useRealTimers();
  });
  const sent = (): SendResult => ({ ok: true, id: 'x' });
  const setup = () => {
    const onTyping = vi.fn();
    const view = render(<Composer disabled={false} onSend={sent} onTyping={onTyping} typingIdleMs={5000} />);
    const input = screen.getByLabelText('Message');
    const type = (value: string): void => {
      fireEvent.change(input, { target: { value } });
    };
    return { onTyping, view, input, type };
  };

  it('starts once while typing and stops after the idle time', () => {
    const { onTyping, type } = setup();
    type('h');
    type('he');
    act(() => {
      vi.advanceTimersByTime(4_000);
    });
    type('hel'); // a keystroke restarts the idle time
    act(() => {
      vi.advanceTimersByTime(4_999);
    });
    expect(onTyping.mock.calls).toEqual([[true]]);
    act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(onTyping.mock.calls).toEqual([[true], [false]]);
  });

  it('stops when the text is cleared, sent, or the composer is disabled or removed; spaces are not typing', () => {
    const { onTyping, input, type, view } = setup();
    type('   ');
    expect(onTyping).not.toHaveBeenCalled();
    type('a');
    type('');
    expect(onTyping.mock.calls).toEqual([[true], [false]]);
    type('hi');
    fireEvent.submit(input.closest('form') as HTMLFormElement);
    expect(onTyping.mock.calls).toEqual([[true], [false], [true], [false]]);
    type('x');
    view.rerender(<Composer disabled onSend={sent} onTyping={onTyping} typingIdleMs={5000} />);
    expect(onTyping.mock.calls.at(-1)).toEqual([false]);
    view.rerender(<Composer disabled={false} onSend={sent} onTyping={onTyping} typingIdleMs={5000} />);
    type('y');
    const before = onTyping.mock.calls.length;
    view.unmount();
    expect(onTyping.mock.calls.length).toBe(before + 1);
    expect(onTyping.mock.calls.at(-1)).toEqual([false]);
    act(() => {
      vi.advanceTimersByTime(10_000);
    });
    expect(onTyping.mock.calls.length).toBe(before + 1); // no stray timer after unmount
  });
});
