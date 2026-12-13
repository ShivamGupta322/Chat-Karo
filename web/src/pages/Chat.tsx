import { useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { AppHeader } from "../components/AppHeader";
import { AreaPanel } from "../components/AreaPanel";
import { BlockedList } from "../components/BlockedList";
import { ConnectionBanner } from "../components/ConnectionBanner";
import { Composer } from "../components/Composer";
import { TypingIndicator } from "../components/TypingIndicator";
import { myReactions } from "../components/MessageExtras";
import { HistoryStatus } from "../components/HistoryStatus";
import { MessageList } from "../components/MessageList";
import { OccupantList } from "../components/OccupantList";
import { ReportDialog } from "../components/ReportDialog";
import { StatusPicker } from "../components/StatusPicker";
import { DevLocationPicker, useArea, useEnteredNotice, usePlaceNames, useRoomAssignment } from "../geo";
import { isBlocked } from "../state/moderation";
import { useModeration } from "../state/ModerationProvider";
import { useRoomStore } from "../state/room";
import { useSessionStore } from "../state/session";
import { ACCESS_FAILURES, useAccessRecovery } from "../state/useAccessRecovery";
import { useAreaRoom } from "../state/useAreaRoom";
import {
  AREA_TEXT,
  CONNECTION_TEXT,
  HISTORY_TEXT,
  MODERATION_TEXT,
  describeJoinFailure,
  describeSendError,
} from "../ui/text";
import { useXmppClient, type ChatMessage, type SendResult } from "../xmpp";

export function Chat({
  mapTileUrl,
  nickname,
  onSignOut,
  banner,
}: {
  mapTileUrl: string | null;
  /** The profile nickname: shown in the header and used as the MUC nick. */
  nickname: string;
  onSignOut: () => void;
  banner?: ReactNode;
}): React.JSX.Element {
  const client = useXmppClient();
  const connection = useSessionStore((s) => s.connection);
  const room = useRoomStore();
  const area = useArea();
  const { blocks, blocked, report } = useModeration();
  // Which room is muted is a trace of where the user was: kept for this page only (ADR-033).
  const [mutedRooms, setMutedRooms] = useState<readonly string[]>([]);
  const [target, setTarget] = useState<ChatMessage | null>(null);
  // Replies and reactions (ADR-037). A reply target belongs to one room: dropped when the room changes.
  const [replyTo, setReplyTo] = useState<ChatMessage | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const sendWithReply = (roomJid: string, body: string): SendResult => {
    const reply =
      replyTo !== null && replyTo.roomJid === roomJid && replyTo.nick !== null
        ? { id: replyTo.id, nick: replyTo.nick }
        : null;
    const res = reply === null ? client.sendGroupchat(roomJid, body) : client.sendGroupchat(roomJid, body, reply);
    if (res.ok) {
      setReplyTo(null);
      setActionError(null);
    }
    return res;
  };

  // geo_service picks the room for the committed cell (ADR-019 D3); the previous room is kept until it answers.
  const cell = area.state.status === "located" ? area.state.cell : null;
  const {
    assignment,
    retry: retryAssign,
    refresh,
  } = useRoomAssignment(cell);
  const entered = useEnteredNotice(assignment);
  const pending = area.state.status === "located" ? area.state.pending : null;
  const placeNames = usePlaceNames(cell?.geohash ?? null, pending?.geohash ?? null);
  // A string: useAreaRoom's effect deps compare it by value, so it is stable per room.
  const desiredRoomJid = assignment.room?.jid ?? null;
  const { retry } = useAreaRoom(client, desiredRoomJid, nickname);
  // A refused join (e.g. after a MongooseIM restart) locates once more and rejoins, once (ADR-020).
  const { phase, recover } = useAccessRecovery({
    client,
    desired: desiredRoomJid,
    nick: nickname,
    refresh,
  });
  const recovering = phase === "recovering";

  // Never show another room's data: until the store has switched to the desired room, show nothing of it.
  const current = room.roomJid !== null && room.roomJid === desiredRoomJid;
  const joined = current && room.status === "joined";
  const muted = joined && mutedRooms.includes(desiredRoomJid);
  const visible = useMemo(
    () =>
      room.timeline.filter((item) => {
        if (item.kind === "notice") return item.nick === undefined || !isBlocked(blocked, item.nick);
        const { nick, isOwn } = item.message;
        return isOwn || nick === null || !isBlocked(blocked, nick);
      }),
    [room.timeline, blocked],
  );
  // The room's own cell, so the label stays correct while a switch is pending.
  const label = assignment.room
    ? AREA_TEXT.placeLabel(assignment.room.cell, placeNames(assignment.room.cell))
    : "";
  const reconnecting = connection.status === "reconnecting";
  // geo_service took the membership away because the user moved (ADR-021). While the new room is
  // being assigned that is part of moving, not a failure: no button, nothing to retry.
  const removed =
    current && room.status === "left" && room.leftReason === "removed";
  const moving = removed && assignment.status === "assigning";
  const accessDenied =
    current &&
    room.status === "failed" &&
    room.failure !== null &&
    ACCESS_FAILURES.has(room.failure.reason) &&
    phase === "exhausted";

  let statusLine: React.ReactNode = null;
  if (recovering) {
    statusLine = AREA_TEXT.joining(label);
  } else if (desiredRoomJid !== null && !current) {
    statusLine = reconnecting
      ? CONNECTION_TEXT.roomReconnecting
      : AREA_TEXT.joining(label);
  } else if (current) {
    if (room.status === "joining") statusLine = AREA_TEXT.joining(label);
    else if (room.status === "joined") {
      statusLine = (
        <>
          You're in{" "}
          {/* Keyed by room: the highlight plays once per area entered. Ink only on accent-soft. */}
          <strong key={label} className="-mx-1 rounded-md px-1 font-semibold text-ink animate-area-flash">
            {label}
          </strong>{" "}
          as {room.nick ?? ""}
        </>
      );
    } else if (room.status === "failed" && room.failure) {
      statusLine = accessDenied
        ? AREA_TEXT.accessDenied
        : describeJoinFailure(room.failure.reason);
    } else if (room.status === "left")
      statusLine = moving
        ? AREA_TEXT.moving
        : removed
          ? AREA_TEXT.removed
          : AREA_TEXT.left;
    else if (room.status === "reconnecting")
      statusLine = CONNECTION_TEXT.roomReconnecting;
  }

  const showRejoin =
    !recovering &&
    !moving &&
    current &&
    (room.status === "failed" || room.status === "left");
  const statusRef = useRef<HTMLParagraphElement>(null);
  const rejoinFocused = useRef(false);
  const hadRejoin = useRef(false);
  // When "Join again" goes away while it has focus (retry -> joining), keep keyboard users on the status line.
  useLayoutEffect(() => {
    if (hadRejoin.current && !showRejoin && rejoinFocused.current) {
      statusRef.current?.focus({ preventScroll: true });
      rejoinFocused.current = false;
    }
    hadRejoin.current = showRejoin;
  }, [showRejoin]);

  const emptyText = joined
    ? room.history.loading
      ? HISTORY_TEXT.emptyLoading
      : "No messages yet. Say hello!"
    : assignment.status === "none"
      ? AREA_TEXT.emptyNoArea
      : assignment.status === "assigning" && assignment.room === null
        ? AREA_TEXT.emptyJoining
        : assignment.status === "failed"
          ? AREA_TEXT.emptyUnassigned
          : current && (room.status === "failed" || room.status === "left")
            ? ""
            : current && room.status === "reconnecting"
              ? CONNECTION_TEXT.roomReconnectingEmpty
              : AREA_TEXT.emptyJoining;

  return (
    <div className="flex min-h-dvh flex-col md:h-dvh">
      <AppHeader connection={connection} name={nickname} onSignOut={onSignOut} />
      {connection.status === "reconnecting" && (
        <ConnectionBanner
          state={connection}
          onRetryNow={() => {
            client.wake("user");
          }}
        />
      )}
      {banner}
      <main className="mx-auto grid w-full max-w-5xl gap-3 p-3 sm:p-4 md:min-h-0 md:flex-1 md:grid-cols-[1fr_16rem] md:grid-rows-[minmax(0,1fr)] md:items-stretch">
        <div className="grid min-w-0 gap-3 md:flex md:min-h-0 md:flex-col">
          <AreaPanel
            area={area.state}
            assignment={assignment}
            entered={entered}
            placeNames={placeNames}
            range={area.range}
            onRangeChange={area.setRange}
            onRetryAssign={retryAssign}
            onShare={area.start}
            onSwitchArea={area.commitMove}
            devHint={import.meta.env.DEV}
          />
          {import.meta.env.DEV && <DevLocationPicker override={area.dev} mapTileUrl={mapTileUrl} />}

          <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
            <p
              ref={statusRef}
              tabIndex={-1}
              role="status"
              className="m-0 text-sm text-ink-muted"
            >
              {statusLine}
            </p>
            {joined && (
              <button
                type="button"
                onClick={() => {
                  setMutedRooms((rooms) =>
                    muted ? rooms.filter((r) => r !== desiredRoomJid) : [...rooms, desiredRoomJid],
                  );
                }}
                className="rounded-lg border border-field bg-surface px-3 py-1 text-sm hover:bg-surface-sunken"
              >
                {muted ? MODERATION_TEXT.unmute : MODERATION_TEXT.mute}
              </button>
            )}
            {showRejoin && (
              <button
                type="button"
                onClick={accessDenied ? recover : retry}
                onFocus={() => {
                  rejoinFocused.current = true;
                }}
                onBlur={(e) => {
                  // A blur caused by the button being removed must not forget that it had focus.
                  if (e.currentTarget.isConnected) rejoinFocused.current = false;
                }}
                className="rounded-lg border border-field bg-surface px-3 py-1 text-sm font-medium text-ink hover:bg-surface-sunken"
              >
                {accessDenied ? AREA_TEXT.accessRetry : AREA_TEXT.rejoin}
              </button>
            )}
          </div>

          <section
            aria-label="Chat"
            className="min-w-0 rounded-2xl border border-line bg-surface shadow-card md:flex md:min-h-0 md:flex-1 md:flex-col"
          >
            {joined && !muted && (
              <HistoryStatus
                history={room.history}
                onRetry={() => {
                  if (room.roomJid !== null) client.retryHistory(room.roomJid);
                }}
              />
            )}
            <MessageList
              items={current && !muted ? visible : []}
              onReport={setTarget}
              onBlock={(nick) => {
                blocks.block(nick);
                // Their messages, and the menu's row with them, are gone: keep focus in the chat.
                statusRef.current?.focus({ preventScroll: true });
              }}
              reactions={current ? room.reactions : undefined}
              selfNick={room.nick}
              isBlocked={(nick) => isBlocked(blocked, nick)}
              onReact={
                joined && !muted
                  ? (message, emoji) => {
                      if (room.roomJid === null) return;
                      const mine = myReactions(room.reactions, message.id, room.nick);
                      const next = mine.includes(emoji) ? mine.filter((e) => e !== emoji) : [...mine, emoji];
                      const res = client.sendReactions(room.roomJid, message.id, next);
                      setActionError(res.ok ? null : describeSendError(res.error));
                    }
                  : undefined
              }
              onReply={joined && !muted ? setReplyTo : undefined}
              busy={current && room.history.loading}
              earlier={
                joined &&
                !muted &&
                room.history.canLoadEarlier &&
                !room.history.loading &&
                !room.history.failed
                  ? {
                      status: room.history.earlier,
                      onLoad: () => {
                        if (room.roomJid !== null) client.loadEarlier(room.roomJid);
                      },
                    }
                  : null
              }
              emptyText={
                muted
                  ? MODERATION_TEXT.muted
                  : joined && room.timeline.length > 0
                    ? MODERATION_TEXT.allHidden
                    : emptyText
              }
            />
            {/* Blocked people and muted rooms show no typing either (ADR-036). */}
            <TypingIndicator
              nicks={
                current && joined && !muted
                  ? room.typing.filter((n) => n !== room.nick && !isBlocked(blocked, n))
                  : []
              }
            />
            <div className="border-t border-line p-3 sm:p-4">
              <Composer
                disabled={!joined || muted}
                onTyping={(typing) => {
                  if (room.roomJid !== null) client.setTyping(room.roomJid, typing);
                }}
                replyingTo={
                  replyTo !== null && current && replyTo.roomJid === room.roomJid && replyTo.nick !== null
                    ? { nick: replyTo.isOwn ? "yourself" : replyTo.nick, body: replyTo.body }
                    : null
                }
                onCancelReply={() => {
                  setReplyTo(null);
                }}
                actionError={actionError}
                onSend={(body) =>
                  room.roomJid === null
                    ? { ok: false, error: "not-joined" }
                    : sendWithReply(room.roomJid, body)
                }
              />
            </div>
          </section>
        </div>
        <div className="min-w-0 md:min-h-0 md:overflow-y-auto">
          <OccupantList
            occupants={current ? room.occupants : []}
            selfNick={room.nick}
            statuses={current ? room.statuses : undefined}
            isBlocked={(nick) => isBlocked(blocked, nick)}
            onBlock={blocks.block}
          />
          <BlockedList blocked={blocked} onUnblock={blocks.unblock} />
          {joined && (
            <StatusPicker
              status={room.nick === null ? null : (room.statuses[room.nick] ?? null)}
              onChange={(status) => {
                client.setStatus(status);
              }}
            />
          )}
        </div>
      </main>
      {target !== null && target.nick !== null && (
        <ReportDialog
          key={target.id}
          nick={target.nick}
          onReport={(reason) => report(target.roomJid, target.id, reason)}
          onBlock={() => {
            if (target.nick !== null) blocks.block(target.nick);
            setTarget(null);
            statusRef.current?.focus({ preventScroll: true });
          }}
          onClose={() => {
            setTarget(null);
          }}
        />
      )}
    </div>
  );
}
