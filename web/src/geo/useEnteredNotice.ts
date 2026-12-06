import { useEffect, useRef, useState } from 'react';
import { ENTERED_NOTICE_MS } from './hysteresis';
import type { RoomAssignment } from './roomAssigner';

/**
 * The area code to announce as "You entered ...", for `durationMs` after the assigned room changes to another
 * area (ADR-024 D7). It names the room actually given, never a candidate. The first assignment after `none`
 * and a re-assignment of the same area announce nothing. Holds an area code only, never a position.
 */
export function useEnteredNotice(
  assignment: RoomAssignment,
  durationMs: number = ENTERED_NOTICE_MS,
): string | null {
  const [notice, setNotice] = useState<string | null>(null);
  const lastCell = useRef<string | null>(null);

  useEffect(() => {
    switch (assignment.status) {
      case 'none':
        lastCell.current = null;
        setNotice(null);
        return;
      case 'failed':
        setNotice(null);
        return;
      case 'assigning':
        return;
      case 'assigned': {
        const cell = assignment.room.cell;
        const previous = lastCell.current;
        lastCell.current = cell;
        if (previous !== null && previous !== cell) setNotice(cell);
        return;
      }
    }
  }, [assignment]);

  // One timer per notice: a newer notice replaces the old one and restarts it.
  useEffect(() => {
    if (notice === null) return;
    const id = setTimeout(() => {
      setNotice(null);
    }, durationMs);
    return () => {
      clearTimeout(id);
    };
  }, [notice, durationMs]);

  return notice;
}
