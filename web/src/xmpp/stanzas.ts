import { normalizeStatus } from './jid';
import { REACTION_EMOJIS, type ReactionEmoji } from './types';
import { xmlEl } from './xml';

export const NS_MUC = 'http://jabber.org/protocol/muc';
export const NS_MUC_USER = 'http://jabber.org/protocol/muc#user';
export const NS_STANZAS = 'urn:ietf:params:xml:ns:xmpp-stanzas';
export const NS_DELAY = 'urn:xmpp:delay';
export const NS_SID = 'urn:xmpp:sid:0';
export const NS_DATA = 'jabber:x:data';
/**
 * "Is typing" marker inside a room presence (ADR-036). Not XEP-0085: MongooseIM's slow mode
 * (min_message_interval) counts bodiless chat-state messages, so they delayed or refused real ones.
 */
export const NS_TYPING = 'urn:chaterl:typing';
export const NS_REACTIONS = 'urn:xmpp:reactions:0';
export const NS_REPLY = 'urn:xmpp:reply:0';
export const NS_HINTS = 'urn:xmpp:hints';

export function buildPresence(): Element {
  return xmlEl('presence');
}

const statusKids = (status: string | null): Element[] =>
  status === null ? [] : [xmlEl('status', {}, [status])];

export function buildJoinPresence(
  roomJid: string,
  nick: string,
  maxStanzas: number,
  status: string | null = null,
): Element {
  return xmlEl('presence', { to: `${roomJid}/${nick}` }, [
    xmlEl('x', { xmlns: NS_MUC }, [xmlEl('history', { maxstanzas: String(maxStanzas) })]),
    ...statusKids(status),
  ]);
}

/** Changes the status (and typing marker) shown in a room already joined (no <x/>: not a join). */
export function buildStatusPresence(
  roomJid: string,
  nick: string,
  status: string | null,
  typing = false,
): Element {
  return xmlEl('presence', { to: `${roomJid}/${nick}` }, [
    ...statusKids(status),
    ...(typing ? [xmlEl('typing', { xmlns: NS_TYPING })] : []),
  ]);
}

export function buildLeavePresence(roomJid: string, nick: string): Element {
  return xmlEl('presence', { to: `${roomJid}/${nick}`, type: 'unavailable' });
}

export function buildGroupchat(
  roomJid: string,
  body: string,
  id: string,
  replyTo?: { id: string; nick: string },
): Element {
  return xmlEl('message', { to: roomJid, type: 'groupchat', id }, [
    xmlEl('body', {}, [body]),
    ...(replyTo === undefined
      ? []
      : [xmlEl('reply', { xmlns: NS_REPLY, to: `${roomJid}/${replyTo.nick}`, id: replyTo.id })]),
  ]);
}

/** XEP-0444. The <store/> hint makes MongooseIM archive it, so reactions survive a reload (ADR-037). */
export function buildReactions(
  roomJid: string,
  targetId: string,
  emojis: readonly ReactionEmoji[],
  id: string,
): Element {
  return xmlEl('message', { to: roomJid, type: 'groupchat', id }, [
    xmlEl(
      'reactions',
      { xmlns: NS_REACTIONS, id: targetId },
      emojis.map((e) => xmlEl('reaction', {}, [e])),
    ),
    xmlEl('store', { xmlns: NS_HINTS }),
  ]);
}

// One emoji: a pictograph (with variation selector, skin tone or ZWJ sequence), a flag, or a keycap.
const EMOJI =
  /^(?:\p{Extended_Pictographic}|\p{Regional_Indicator}{2}|[#*0-9]\uFE0F?\u20E3)(?:\uFE0F|\p{Emoji_Modifier}|\u200D\p{Extended_Pictographic}\uFE0F?)*$/u;
const MAX_REACTIONS = 12;

/** Keeps single emoji only, once each: the quick ones first in palette order, then the rest as sent. */
export function cleanReactions(raw: readonly string[]): ReactionEmoji[] {
  const valid = new Set(raw.map((r) => r.trim()).filter((r) => r.length <= 32 && EMOJI.test(r)));
  const quick: string[] = REACTION_EMOJIS.filter((e) => valid.has(e));
  const rest = [...valid].filter((e) => !quick.includes(e));
  return [...quick, ...rest].slice(0, MAX_REACTIONS);
}

export interface ParsedReactions {
  roomJid: string;
  nick: string;
  targetId: string;
  emojis: ReactionEmoji[];
  delayedAt: number | null;
}

/** A groupchat <reactions/> from an occupant; null for anything else (including a message with a body). */
export function parseReactions(el: Element): ParsedReactions | null {
  if (el.localName !== 'message' || el.getAttribute('type') !== 'groupchat') return null;
  if ((kids(el, 'body')[0]?.textContent ?? '').trim() !== '') return null;
  const from = el.getAttribute('from');
  if (from === null) return null;
  const { bare, resource } = splitFrom(from);
  if (resource === null) return null;
  const r = kids(el, 'reactions', NS_REACTIONS)[0];
  const targetId = r?.getAttribute('id') ?? '';
  if (r === undefined || targetId === '' || targetId.length > 256) return null;
  const emojis = cleanReactions(kids(r, 'reaction').slice(0, 20).map((x) => x.textContent ?? ''));
  return { roomJid: bare, nick: resource, targetId, emojis, delayedAt: delayOf(el) };
}

function delayOf(el: Element): number | null {
  const stamp = kids(el, 'delay', NS_DELAY)[0]?.getAttribute('stamp');
  if (!stamp) return null;
  const t = Date.parse(stamp);
  return Number.isNaN(t) ? null : t;
}

export function buildIqErrorReply(iq: Element): Element {
  const attrs: Record<string, string> = { type: 'error', id: iq.getAttribute('id') ?? '' };
  const from = iq.getAttribute('from');
  if (from !== null) attrs.to = from;
  return xmlEl('iq', attrs, [
    xmlEl('error', { type: 'cancel' }, [xmlEl('service-unavailable', { xmlns: NS_STANZAS })]),
  ]);
}

function kids(el: Element, localName: string, ns?: string): Element[] {
  return Array.from(el.children).filter(
    (c) => c.localName === localName && (ns === undefined || c.namespaceURI === ns),
  );
}

export function parseErrorCondition(el: Element): string {
  const err = kids(el, 'error')[0];
  if (!err) return 'undefined-condition';
  const cond = Array.from(err.children).find((c) => c.namespaceURI === NS_STANZAS);
  return cond ? cond.localName : 'undefined-condition';
}

export interface MucPresence {
  roomJid: string;
  nick: string;
  kind: 'available' | 'unavailable' | 'error';
  statusCodes: ReadonlySet<string>;
  /** The occupant's short status (the <status/> text), cleaned; null = none. */
  status: string | null;
  /** The occupant is typing (our own marker, ADR-036). Only ever true for 'available'. */
  typing: boolean;
  errorCondition?: string;
}

function splitFrom(from: string): { bare: string; resource: string | null } {
  const i = from.indexOf('/');
  if (i < 0) return { bare: from, resource: null };
  const res = from.slice(i + 1);
  return { bare: from.slice(0, i), resource: res === '' ? null : res };
}

export function parseMucPresence(el: Element): MucPresence | null {
  if (el.localName !== 'presence') return null;
  const from = el.getAttribute('from');
  if (from === null) return null;
  const { bare, resource } = splitFrom(from);
  const type = el.getAttribute('type');
  const isError = type === 'error';
  if (resource === null && !isError) return null;
  if (type !== null && type !== 'unavailable' && !isError) return null;

  const codes = new Set<string>();
  // MongooseIM 6.2.1 sends self-presence codes (110/201) in the plain muc namespace, other
  // servers use muc#user. Accept both; ignore jabber:x:data and any other namespace.
  const xs = [...kids(el, 'x', NS_MUC_USER), ...kids(el, 'x', NS_MUC)];
  for (const x of xs) {
    for (const s of kids(x, 'status')) {
      const code = s.getAttribute('code');
      if (code !== null) codes.add(code);
    }
  }
  const result: MucPresence = {
    roomJid: bare,
    nick: resource ?? '',
    kind: isError ? 'error' : type === 'unavailable' ? 'unavailable' : 'available',
    statusCodes: codes,
    status: normalizeStatus(kids(el, 'status')[0]?.textContent ?? ''),
    typing: !isError && type === null && kids(el, 'typing', NS_TYPING).length > 0,
  };
  if (isError) result.errorCondition = parseErrorCondition(el);
  return result;
}

export interface ParsedGroupchat {
  roomJid: string;
  nick: string | null;
  body: string;
  id: string | null;
  stanzaId: string | null;
  delayedAt: number | null;
  /** XEP-0461 reply target id; null when it is not a reply */
  replyTo: string | null;
}

export function parseGroupchat(el: Element): ParsedGroupchat | null {
  if (el.localName !== 'message' || el.getAttribute('type') !== 'groupchat') return null;
  const from = el.getAttribute('from');
  if (from === null) return null;
  const bodyEl = kids(el, 'body')[0];
  const body = bodyEl?.textContent ?? '';
  if (body.trim() === '') return null;
  const { bare, resource } = splitFrom(from);

  let stanzaId: string | null = null;
  for (const s of kids(el, 'stanza-id', NS_SID)) {
    const id = s.getAttribute('id');
    if (s.getAttribute('by') === bare && id !== null && id !== '') {
      stanzaId = id;
      break;
    }
  }

  let delayedAt: number | null = null;
  const delay = kids(el, 'delay', NS_DELAY)[0];
  const stamp = delay?.getAttribute('stamp');
  if (stamp) {
    const t = Date.parse(stamp);
    if (!Number.isNaN(t)) delayedAt = t;
  }

  const replyId = kids(el, 'reply', NS_REPLY)[0]?.getAttribute('id') ?? '';
  const replyTo = replyId === '' || replyId.length > 256 ? null : replyId;
  return { roomJid: bare, nick: resource, body, id: el.getAttribute('id'), stanzaId, delayedAt, replyTo };
}

export const NS_PING = 'urn:xmpp:ping';

export function buildPing(to: string, id: string): Element {
  return xmlEl('iq', { type: 'get', to, id }, [xmlEl('ping', { xmlns: NS_PING })]);
}

export function isPingRequest(el: Element): boolean {
  return (
    el.localName === 'iq' &&
    el.getAttribute('type') === 'get' &&
    kids(el, 'ping', NS_PING).length > 0
  );
}

export function buildIqResult(iq: Element): Element {
  const attrs: Record<string, string> = { type: 'result', id: iq.getAttribute('id') ?? '' };
  const from = iq.getAttribute('from');
  if (from !== null) attrs.to = from;
  return xmlEl('iq', attrs);
}
