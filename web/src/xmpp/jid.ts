import { MAX_NICK_LENGTH, MAX_STATUS_LENGTH } from './types';

export function bareJid(jid: string): string {
  const i = jid.indexOf('/');
  return i < 0 ? jid : jid.slice(0, i);
}

export function resourceOf(jid: string): string | null {
  const i = jid.indexOf('/');
  return i < 0 || i === jid.length - 1 ? null : jid.slice(i + 1);
}

export function localpartOf(jid: string): string {
  const bare = bareJid(jid);
  const i = bare.indexOf('@');
  return i < 0 ? '' : bare.slice(0, i);
}

const ROOM_LOCALPART = /^[a-z0-9][a-z0-9_.-]{0,63}$/;

export function isValidRoomJid(jid: string, mucDomain: string): boolean {
  const at = jid.indexOf('@');
  if (at < 0) return false;
  return jid.slice(at + 1) === mucDomain && ROOM_LOCALPART.test(jid.slice(0, at));
}

export function normalizeNick(raw: string): string | null {
  const nick = raw.trim();
  const len = [...nick].length;
  if (len < 1 || len > MAX_NICK_LENGTH) return null;
  if (/\p{Cc}/u.test(nick)) return null;
  return nick;
}

/**
 * A presence status fit to send or show: one line, no control or text-direction characters, at most
 * MAX_STATUS_LENGTH; null when nothing is left. Applied to our own and to everyone else's.
 */
export function normalizeStatus(raw: string): string | null {
  const text = raw
    .replace(/[\p{Cc}\p{Cs}\p{Zl}\p{Zp}\p{Bidi_Control}\ufffe\uffff]/gu, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  const cut = [...text].slice(0, MAX_STATUS_LENGTH).join('').trim();
  return cut === '' ? null : cut;
}

/** The domain part of a bare or full JID (empty when there is no @). */
export function domainOf(jid: string): string {
  const bare = bareJid(jid);
  const i = bare.indexOf('@');
  return i < 0 ? '' : bare.slice(i + 1);
}
