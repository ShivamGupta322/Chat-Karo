import { describe, expect, it } from 'vitest';
import {
  NS_PING,
  NS_TYPING,
  parseReactions,
  buildStatusPresence,
  buildGroupchat,
  buildIqResult,
  buildPing,
  isPingRequest,
  buildIqErrorReply,
  buildJoinPresence,
  buildLeavePresence,
  parseErrorCondition,
  parseGroupchat,
  parseMucPresence,
} from '../../src/xmpp/stanzas';
import {
  CAPTURED_LEAVE,
  CAPTURED_SELF_201,
  CAPTURED_SUBJECT,
  ROOM,
  groupchat,
  parse,
  presence,
  presenceError,
} from '../fixtures/stanzas';

describe('builders', () => {
  it('join presence', () => {
    const el = buildJoinPresence(ROOM, 'alice', 20);
    expect(el.localName).toBe('presence');
    expect(el.getAttribute('to')).toBe(`${ROOM}/alice`);
    const x = el.firstElementChild;
    expect(x?.namespaceURI).toBe('http://jabber.org/protocol/muc');
    expect(x?.firstElementChild?.getAttribute('maxstanzas')).toBe('20');
  });
  it('leave presence', () => {
    const el = buildLeavePresence(ROOM, 'alice');
    expect(el.getAttribute('type')).toBe('unavailable');
    expect(el.getAttribute('to')).toBe(`${ROOM}/alice`);
  });
  it('groupchat escapes the body', () => {
    const el = buildGroupchat(ROOM, '<b>&"', 'id1');
    expect(el.getAttribute('type')).toBe('groupchat');
    expect(el.getAttribute('id')).toBe('id1');
    const xml = new XMLSerializer().serializeToString(el);
    expect(xml).not.toContain('<b>');
    expect(parse(xml).querySelector('body')?.textContent).toBe('<b>&"');
  });
  it('iq error reply swaps addresses and keeps id', () => {
    const r = buildIqErrorReply(
      parse('<iq from="a@b/c" to="x@y" type="get" id="q1"><ping xmlns="urn:xmpp:ping"/></iq>'),
    );
    expect(r.getAttribute('to')).toBe('a@b/c');
    expect(r.getAttribute('id')).toBe('q1');
    expect(r.getAttribute('type')).toBe('error');
    expect(r.querySelector('service-unavailable')).not.toBeNull();
  });
});

describe('parseGroupchat', () => {
  it('parses a live message', () => {
    const m = parseGroupchat(groupchat('bob', 'hi'));
    expect(m).toMatchObject({ roomJid: ROOM, nick: 'bob', body: 'hi', id: 'm1', delayedAt: null });
  });
  it('reads a valid delay stamp', () => {
    const m = parseGroupchat(
      groupchat('bob', 'hi', '<delay xmlns="urn:xmpp:delay" stamp="2024-01-02T03:04:05Z"/>'),
    );
    expect(m?.delayedAt).toBe(Date.parse('2024-01-02T03:04:05Z'));
  });
  it('ignores an invalid stamp', () => {
    const m = parseGroupchat(
      groupchat('bob', 'hi', '<delay xmlns="urn:xmpp:delay" stamp="nope"/>'),
    );
    expect(m?.delayedAt).toBeNull();
  });
  it('room-originated has nick null', () => {
    expect(parseGroupchat(groupchat(null, 'welcome'))?.nick).toBeNull();
  });
  it('subject-only is null', () => {
    expect(
      parseGroupchat(
        parse(`<message from="${ROOM}" type="groupchat"><subject>x</subject></message>`),
      ),
    ).toBeNull();
  });
  it('empty/whitespace body is null', () => {
    expect(parseGroupchat(groupchat('bob', ''))).toBeNull();
    expect(parseGroupchat(groupchat('bob', '   '))).toBeNull();
  });
  it('type=chat is null', () => {
    expect(
      parseGroupchat(parse(`<message from="${ROOM}/bob" type="chat"><body>x</body></message>`)),
    ).toBeNull();
  });
  it('uses stanza-id by the room', () => {
    const m = parseGroupchat(
      groupchat('bob', 'hi', `<stanza-id xmlns="urn:xmpp:sid:0" id="S1" by="${ROOM}"/>`),
    );
    expect(m?.stanzaId).toBe('S1');
  });
  it('ignores stanza-id with a foreign by', () => {
    const m = parseGroupchat(
      groupchat('bob', 'hi', '<stanza-id xmlns="urn:xmpp:sid:0" id="S1" by="evil@x"/>'),
    );
    expect(m?.stanzaId).toBeNull();
  });
});

describe('parseMucPresence', () => {
  it('self with 110', () => {
    const p = parseMucPresence(presence('alice', ['110']));
    expect(p?.kind).toBe('available');
    expect(p?.nick).toBe('alice');
    expect(p?.statusCodes.has('110')).toBe(true);
  });
  it('110 + 201', () => {
    const p = parseMucPresence(presence('alice', ['110', '201']));
    expect([...(p?.statusCodes ?? [])].sort()).toEqual(['110', '201']);
  });
  it('110 + 210 server-assigned nick', () => {
    const p = parseMucPresence(presence('alice-1', ['110', '210']));
    expect(p?.nick).toBe('alice-1');
    expect(p?.statusCodes.has('210')).toBe(true);
  });
  it('unavailable with 307', () => {
    const p = parseMucPresence(presence('alice', ['110', '307'], 'unavailable'));
    expect(p?.kind).toBe('unavailable');
    expect(p?.statusCodes.has('307')).toBe(true);
  });
  it('error conflict', () => {
    const p = parseMucPresence(presenceError('conflict'));
    expect(p?.kind).toBe('error');
    expect(p?.errorCondition).toBe('conflict');
  });
  it('error registration-required', () => {
    expect(parseMucPresence(presenceError('registration-required'))?.errorCondition).toBe(
      'registration-required',
    );
  });
  it('does not read status inside a non-MUC x', () => {
    const el = parse(
      `<presence from="${ROOM}/bob"><x xmlns="jabber:x:data"><status code="110"/></x></presence>`,
    );
    expect(parseMucPresence(el)?.statusCodes.size).toBe(0);
  });
  it('non-MUC presence with bare from is null', () => {
    expect(parseMucPresence(parse('<presence from="bob@chaterl.localhost"/>'))).toBeNull();
  });
});

describe('captured MongooseIM frames', () => {
  it('reads 110 and 201 from the plain muc namespace', () => {
    const p = parseMucPresence(CAPTURED_SELF_201);
    expect([...(p?.statusCodes ?? [])].sort()).toEqual(['110', '201']);
    expect(p?.nick).toBe('alice');
  });
  it('reads 110 from an unavailable self presence in the plain muc namespace', () => {
    const p = parseMucPresence(CAPTURED_LEAVE);
    expect(p?.kind).toBe('unavailable');
    expect([...(p?.statusCodes ?? [])]).toEqual(['110']);
  });
  it('the room subject message still parses to null', () => {
    expect(parseGroupchat(CAPTURED_SUBJECT)).toBeNull();
  });
});

describe('parseErrorCondition', () => {
  it('defaults when <error> is missing', () => {
    expect(parseErrorCondition(parse('<message type="error"/>'))).toBe('undefined-condition');
  });
});

describe('XEP-0199 ping stanzas', () => {
  it('buildPing makes an iq get with a ping child in urn:xmpp:ping', () => {
    const el = buildPing('chaterl.localhost', 'p1');
    expect(el.localName).toBe('iq');
    expect(el.getAttribute('type')).toBe('get');
    expect(el.getAttribute('to')).toBe('chaterl.localhost');
    expect(el.getAttribute('id')).toBe('p1');
    const ping = el.children[0];
    expect(ping?.localName).toBe('ping');
    expect(ping?.namespaceURI).toBe(NS_PING);
  });

  it('isPingRequest accepts a ping get and rejects other iqs', () => {
    expect(
      isPingRequest(parse("<iq type='get' id='p1'><ping xmlns='urn:xmpp:ping'/></iq>")),
    ).toBe(true);
    expect(isPingRequest(parse("<iq type='get' id='p1'><ping xmlns='urn:other'/></iq>"))).toBe(false);
    expect(
      isPingRequest(parse("<iq type='result' id='p1'><ping xmlns='urn:xmpp:ping'/></iq>")),
    ).toBe(false);
    expect(isPingRequest(parse("<iq type='get' id='p1'><query xmlns='x:y'/></iq>"))).toBe(false);
  });

  it('buildIqResult copies the id and addresses the sender', () => {
    const el = buildIqResult(parse("<iq type='get' id='p1' from='chaterl.localhost'/>"));
    expect(el.getAttribute('type')).toBe('result');
    expect(el.getAttribute('id')).toBe('p1');
    expect(el.getAttribute('to')).toBe('chaterl.localhost');
    expect(el.children).toHaveLength(0);
  });
});

describe('typing marker (ADR-036)', () => {
  const p = (xml: string): Element => new DOMParser().parseFromString(xml, 'application/xml').documentElement;
  it('is built only when typing, next to the status', () => {
    const on = buildStatusPresence('r@muc.x', 'alice', 'Hi', true);
    expect(on.getElementsByTagName('status')[0]?.textContent).toBe('Hi');
    expect(on.getElementsByTagNameNS(NS_TYPING, 'typing')).toHaveLength(1);
    expect(buildStatusPresence('r@muc.x', 'alice', null).children).toHaveLength(0);
  });
  it('is read only from an available presence in our namespace', () => {
    const typing = (xml: string): boolean | undefined => parseMucPresence(p(xml))?.typing;
    expect(typing(`<presence xmlns="jabber:client" from="r@muc.x/bob"><typing xmlns="${NS_TYPING}"/></presence>`)).toBe(true);
    expect(typing('<presence xmlns="jabber:client" from="r@muc.x/bob"/>')).toBe(false);
    expect(typing('<presence xmlns="jabber:client" from="r@muc.x/bob"><typing xmlns="urn:other"/></presence>')).toBe(false);
    expect(
      typing(`<presence xmlns="jabber:client" type="unavailable" from="r@muc.x/bob"><typing xmlns="${NS_TYPING}"/></presence>`),
    ).toBe(false);
  });
});

describe('replies and reactions (ADR-037)', () => {
  const p = (xml: string): Element => new DOMParser().parseFromString(xml, 'application/xml').documentElement;
  it('reads a reaction from an occupant: single emoji only, once each, quick ones first; not from a message with a body', () => {
    const r = parseReactions(
      p('<message xmlns="jabber:client" from="r@muc.x/bob" type="groupchat"><reactions xmlns="urn:xmpp:reactions:0" id="S1"><reaction>💩</reaction><reaction>😂</reaction><reaction>👍</reaction><reaction>👍</reaction><reaction>hello</reaction><reaction>👍🏽</reaction><reaction>🇮🇳</reaction><reaction>👨‍👩‍👧</reaction><reaction>😂😂</reaction></reactions></message>'),
    );
    expect(r).toMatchObject({ roomJid: 'r@muc.x', nick: 'bob', targetId: 'S1', emojis: ['👍', '😂', '💩', '👍🏽', '🇮🇳', '👨‍👩‍👧'] });
    expect(parseReactions(p('<message xmlns="jabber:client" from="r@muc.x/bob" type="groupchat"><body>hi</body><reactions xmlns="urn:xmpp:reactions:0" id="S1"/></message>'))).toBeNull();
    expect(parseReactions(p('<message xmlns="jabber:client" from="r@muc.x" type="groupchat"><reactions xmlns="urn:xmpp:reactions:0" id="S1"/></message>'))).toBeNull();
    expect(parseReactions(p('<message xmlns="jabber:client" from="r@muc.x/bob" type="groupchat"><reactions xmlns="urn:xmpp:reactions:0"/></message>'))).toBeNull();
  });
  it('reads a reply reference, and builds one', () => {
    const m = parseGroupchat(p('<message xmlns="jabber:client" from="r@muc.x/bob" type="groupchat"><body>re</body><reply xmlns="urn:xmpp:reply:0" id="S1"/></message>'));
    expect(m?.replyTo).toBe('S1');
    expect(parseGroupchat(p('<message xmlns="jabber:client" from="r@muc.x/bob" type="groupchat"><body>x</body></message>'))?.replyTo).toBeNull();
    const built = buildGroupchat('r@muc.x', 're', 'id1', { id: 'S1', nick: 'bob' });
    expect(built.getElementsByTagNameNS('urn:xmpp:reply:0', 'reply')[0]?.getAttribute('to')).toBe('r@muc.x/bob');
  });
});
