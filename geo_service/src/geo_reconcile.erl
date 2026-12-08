%% Membership reconciliation (ADR-022): after a geo_service restart, a geo_membership restart or
%% whenever geo_service loads a cell room, make sure no user stays a `member` of a cell room
%% they are not tracked in, except users who are in that room right now (they are adopted as
%% "current" there, so their next move revokes it through the normal ADR-021 path).
%%
%% One supervised gen_server with one FIFO, deduplicated queue of units (ADR-027):
%%   {room, RoomJid}                      reconcile the members of one room (above);
%%   {expire, User, Room, Cutoff}         expiry check of one tracked membership.
%% Producers:
%%   - a sweep: listRooms (loaded rooms only, as the room owner) -> every cell room is enqueued;
%%     after a sweep finishes the next one is armed `sweep_interval_ms` later (periodic sweep:
%%     rooms loaded behind geo_service's back, e.g. by a MongooseIM IQ restore, are cleaned);
%%   - room_loaded/1, cast by geo_room_access:load_room/3 every time geo_service loads a room;
%%   - request_sweep/0, cast by geo_membership:init/1 (its table is empty again);
%%   - the expiry tick (every `expiry_tick_ms`): tracked memberships idle for `expiry_ms`, or
%%     with pending revokes, are queued (at most 512 per tick); when geo_membership holds more
%%     than `max_rows` rows the oldest excess is queued as forced units (window skipped).
%% The queue is drained one admin call ("unit") per `work` message with a short pause, so at most
%% one admin call is in flight and the process never blocks startup or readiness (init/1 only arms
%% timers). Per member, under that user's lock (geo_membership), decide/3 applies the rule:
%%   tracked here -> keep; tracked elsewhere -> revoke here; untracked + in the room -> adopt;
%%   untracked + not in the room -> revoke; untracked + occupancy unknown -> skip (fail safe).
%% An expire unit (under the user's lock): no row or the user moved -> gone; pending revokes are
%% retried; still inside the window -> fresh; else the occupancy read decides: occupant -> the
%% activity time is refreshed (kept); not an occupant -> revoke, forget (expired); room not loaded
%% -> forget without loading it (expired); any other read error -> skipped (never revoke blind).
%% A unit holds a user's lock for at most 4 s, so a live /api/locate (8 s) always gets it.
%% MongooseIM unreachable: the room (or the sweep) is retried with exponential backoff, one
%% warning per streak.
%%
%% Privacy: admin responses carry user JIDs and room JIDs. Nothing here logs them (nor an exit
%% reason): events carry atoms and counts only, format_status/1 reduces the state to counts, and
%% every callback converts an unexpected failure into a bare atom exit.
%% geo_xmpp_admin, geo_membership, geo_room_access and geo_auth calls are fully qualified (the
%% tests mock them).
-module(geo_reconcile).
-behaviour(gen_server).

-export([start_link/1]).
-export([request_sweep/0, room_loaded/1, sweep_now/0, expire_now/1]).
-export([decide/3, backoff_ms/1, expire_precheck/3, expire_verdict/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).
-export_type([cfg/0, counts/0, expiry_counts/0, unit/0]).

-define(UNIT_DEADLINE_MS, 4000).
-define(PAUSE_MS, 20).
-define(MAX_QUEUE, 4096).
-define(BACKOFF_BASE, 5000).
-define(BACKOFF_CAP, 300000).
-define(MAX_CALL_MS, 5000).
-define(MIN_CALL_MS, 250).
-define(SWEEP_NOW_TIMEOUT, 120000).
-define(MAX_EXPIRY_PER_TICK, 512).

-type cfg() :: #{
    admin := geo_xmpp_admin:admin(),
    xmpp_domain := binary(),
    muc_domain := binary(),
    room_owner := binary(),
    start_delay_ms := non_neg_integer(),
    sweep_interval_ms := pos_integer(),
    expiry_ms := pos_integer(),
    expiry_tick_ms := pos_integer(),
    max_rows := pos_integer()
}.
-type expiry_counts() :: #{
    expired := non_neg_integer(),
    kept := non_neg_integer(),
    fresh := non_neg_integer(),
    gone := non_neg_integer(),
    failed := non_neg_integer(),
    busy := non_neg_integer(),
    skipped := non_neg_integer()
}.
-type unit() ::
    {room, binary()}
    | {expire, User :: binary(), Room :: binary(), Cutoff :: integer() | force}.
-type unit_key() :: {room, binary()} | {expire, binary(), binary()}.
-type expiry_outcome() :: expired | kept | fresh | gone | failed | busy | skipped.
-type precheck() :: gone | fresh | check.
-type verdict() :: keep | revoke | forget | skip.
-type timer_kind() :: list | work | tick.
-type counts() :: #{
    rooms := non_neg_integer(),
    members := non_neg_integer(),
    kept := non_neg_integer(),
    adopted := non_neg_integer(),
    revoked := non_neg_integer(),
    failed := non_neg_integer(),
    busy := non_neg_integer(),
    skipped := non_neg_integer()
}.
-type outcome() :: kept | adopted | revoked | failed | busy | skipped.
-type action() :: keep | adopt | revoke | skip.
-type state() :: #{
    cfg := cfg(),
    queue := queue:queue(unit()),
    queued := #{unit_key() => true},
    qlen := non_neg_integer(),
    current := none | {Room :: binary(), Members :: [binary()]},
    attempt := non_neg_integer(),
    sweeping := boolean(),
    counts := counts(),
    ecounts := expiry_counts(),
    list_t := undefined | reference(),
    work_t := undefined | reference(),
    tick_t := undefined | reference(),
    %% The tag carried by the one valid armed message of each kind; others are stale.
    tags := #{timer_kind() => reference()},
    deferred := boolean(),
    full_logged := boolean(),
    waiters := [gen_server:from()],
    ewaiters := [gen_server:from()]
}.

%%% API ------------------------------------------------------------------------------------

-spec start_link(cfg()) -> gen_server:start_ret().
start_link(Cfg) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Cfg, []).

%% Ask for a sweep (after the start delay). A cast: a no-op while this process is not running.
-spec request_sweep() -> ok.
request_sweep() ->
    gen_server:cast(?MODULE, request_sweep).

%% geo_service just loaded this room: reconcile its memberships. A cast, never waited for.
-spec room_loaded(RoomJid :: binary()) -> ok.
room_loaded(RoomJid) ->
    gen_server:cast(?MODULE, {room_loaded, RoomJid}).

%% Ops/test hook: list the rooms now, drain the whole queue, answer with the counts.
-spec sweep_now() -> {ok, counts()} | {error, unavailable | busy}.
sweep_now() ->
    try gen_server:call(?MODULE, sweep_now, ?SWEEP_NOW_TIMEOUT) of
        {ok, Counts} when is_map(Counts) -> {ok, Counts};
        {error, unavailable} -> {error, unavailable};
        _ -> {error, busy}
    catch
        exit:_ -> {error, busy}
    end.

%% Ops/test hook: queue the expiry checks of every tracked row idle for WindowMs or longer (0:
%% every row), drain the whole queue, answer with the expiry counts of that drain (counts only).
-spec expire_now(WindowMs :: non_neg_integer()) -> {ok, expiry_counts()} | {error, busy}.
expire_now(WindowMs) when is_integer(WindowMs), WindowMs >= 0 ->
    try gen_server:call(?MODULE, {expire_now, WindowMs}, ?SWEEP_NOW_TIMEOUT) of
        {ok, Counts} when is_map(Counts) -> {ok, Counts};
        _ -> {error, busy}
    catch
        exit:_ -> {error, busy}
    end.

%%% Pure rules -----------------------------------------------------------------------------

%% What to do with a MEMBER of Room, given where geo_membership tracks them and whether they are
%% an occupant of Room right now.
-spec decide(Tracked :: {ok, binary()} | none, Room :: binary(), Occupant :: boolean() | unknown) ->
    action().
decide({ok, Room}, Room, _Occupant) -> keep;
decide({ok, _Other}, _Room, _Occupant) -> revoke;
decide(none, _Room, true) -> adopt;
decide(none, _Room, false) -> revoke;
decide(none, _Room, unknown) -> skip.

%% What an expire unit does first, from the row as read under the lock. A row that is gone or
%% whose current room differs from the unit's room is `gone` (the user moved or was forgotten);
%% a row active since the cutoff is `fresh`; force skips the window.
-spec expire_precheck({ok, geo_membership:entry()} | none, Room :: binary(), integer() | force) ->
    precheck().
expire_precheck(none, _Room, _Cutoff) ->
    gone;
expire_precheck({ok, #{current := Current}}, Room, _Cutoff) when Current =/= Room ->
    gone;
expire_precheck({ok, #{active_ms := Active}}, _Room, Cutoff) when
    is_integer(Cutoff), Active >= Cutoff
->
    fresh;
expire_precheck({ok, _Entry}, _Room, _Cutoff) ->
    check.

%% What to do after the occupancy read of the user's current room.
-spec expire_verdict(boolean() | room_not_found | unknown) -> verdict().
expire_verdict(true) -> keep;
expire_verdict(false) -> revoke;
expire_verdict(room_not_found) -> forget;
expire_verdict(unknown) -> skip.

%% 5000, 10000, 20000, ... capped at 300000.
-spec backoff_ms(Attempt :: pos_integer()) -> pos_integer().
backoff_ms(Attempt) when Attempt >= 1 ->
    min(?BACKOFF_CAP, ?BACKOFF_BASE * (1 bsl min(Attempt - 1, 20))).

%%% gen_server -----------------------------------------------------------------------------

%% Only arms a timer: startup and readiness never wait for MongooseIM.
-spec init(cfg()) -> {ok, state()}.
init(#{start_delay_ms := Delay, expiry_tick_ms := Tick} = Cfg) ->
    State = #{
        cfg => Cfg,
        queue => queue:new(),
        queued => #{},
        qlen => 0,
        current => none,
        attempt => 0,
        sweeping => false,
        counts => zero_counts(),
        ecounts => zero_ecounts(),
        list_t => undefined,
        work_t => undefined,
        tick_t => undefined,
        tags => #{},
        deferred => false,
        full_logged => false,
        waiters => [],
        ewaiters => []
    },
    {ok, arm_tick(Tick, arm_list(Delay, State))}.

-spec handle_call(term(), gen_server:from(), state()) ->
    {noreply, state()} | {reply, term(), state()}.
handle_call(sweep_now, From, #{waiters := Waiters} = State) ->
    guarded(fun() ->
        {noreply, arm_list(0, State#{waiters := [From | Waiters]})}
    end);
handle_call({expire_now, Window}, From, #{ewaiters := Waiters} = State) ->
    guarded(fun() ->
        Cutoff = erlang:monotonic_time(millisecond) - Window,
        Rows = geo_membership:expiry_candidates(Cutoff, ?MAX_EXPIRY_PER_TICK),
        Units = [{expire, U, R, Cutoff} || {U, R} <- Rows],
        Queued = enqueue_all(Units, State#{ewaiters := [From | Waiters]}),
        {noreply, ensure_work(0, Queued)}
    end);
handle_call(_Request, _From, State) ->
    {reply, {error, unavailable}, State}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(request_sweep, #{cfg := #{start_delay_ms := Delay}} = State) ->
    guarded(fun() -> {noreply, arm_list_soon(Delay, State)} end);
handle_cast({room_loaded, Room}, State) ->
    guarded(fun() ->
        {noreply, ensure_work(0, enqueue_all([{room, Room}], State))}
    end);
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({timer, Kind, Ref}, #{tags := Tags} = State) when is_reference(Ref) ->
    guarded(fun() ->
        case Tags of
            #{Kind := Ref} ->
                {noreply, fired(Kind, State#{tags := maps:remove(Kind, Tags)})};
            _ ->
                %% A stale message of a timer that was re-armed or cancelled.
                {noreply, State}
        end
    end);
handle_info(_Info, State) ->
    {noreply, State}.

-spec fired(timer_kind(), state()) -> state().
fired(list, State) -> do_list(State#{list_t := undefined});
fired(work, State) -> do_work(State#{work_t := undefined});
fired(tick, State) -> do_tick(State#{tick_t := undefined}).

%% Counts only: the real state holds room and user JIDs, the last message and the exit reason
%% can too; all would otherwise be printed in a crash report.
-spec format_status(map()) -> map().
format_status(Status) ->
    Counts =
        case Status of
            #{state := #{qlen := Queued, attempt := Attempt, sweeping := Sweeping}} ->
                #{queued => Queued, attempt => Attempt, sweeping => Sweeping};
            _ ->
                #{}
        end,
    Redacted = maps:map(
        fun
            (message, _) -> redacted;
            (reason, _) -> redacted;
            (log, _) -> [];
            (_, V) -> V
        end,
        Status
    ),
    Redacted#{state => Counts}.

%%% Sweep ----------------------------------------------------------------------------------

%% listRooms as the room owner, enqueue every cell room.
-spec do_list(state()) -> state().
do_list(#{cfg := Cfg} = State) ->
    #{admin := Admin, muc_domain := MucDomain} = Cfg,
    case with_timeout(deadline(?MAX_CALL_MS)) of
        {error, unavailable} ->
            list_failed(unavailable, State);
        {ok, Timeout} ->
            case geo_xmpp_admin:list_rooms(Admin, MucDomain, owner_bare(Cfg), Timeout) of
                {ok, Rooms} ->
                    listed(Rooms, State);
                {error, unavailable} ->
                    list_failed(unavailable, State);
                {error, Reason} ->
                    logger:warning(#{
                        event => reconcile_failed, step => list_rooms, reason => Reason
                    }),
                    list_failed(Reason, State)
            end
    end.

-spec listed([binary()], state()) -> state().
listed(Rooms, #{cfg := #{muc_domain := MucDomain}, sweeping := Sweeping} = State) ->
    Cells = [R || R <- Rooms, geo_room_name:is_room_jid(R, MucDomain)],
    Fresh =
        case Sweeping of
            true -> State;
            false -> State#{sweeping := true, counts := zero_counts()}
        end,
    #{counts := Counts1} = Fresh,
    Counts2 = Counts1#{rooms := maps:get(rooms, Counts1) + length(Cells)},
    Enqueued = enqueue_all([{room, R} || R <- Cells], Fresh#{
        counts := Counts2, attempt := 0, deferred := false
    }),
    ensure_work(0, Enqueued).

%% Back off and retry the listing; whoever waits in sweep_now gets `unavailable`.
-spec list_failed(term(), state()) -> state().
list_failed(Reason, #{attempt := Attempt, waiters := Waiters} = State) ->
    _ = [gen_server:reply(From, {error, unavailable}) || From <- Waiters],
    Next = Attempt + 1,
    Delay = backoff_ms(Next),
    Deferred =
        case Reason of
            unavailable -> defer(Delay, State);
            _ -> State
        end,
    arm_list(Delay, Deferred#{attempt := Next, waiters := []}).

%% One warning per unavailability streak.
-spec defer(pos_integer(), state()) -> state().
defer(Delay, #{deferred := true} = State) ->
    _ = Delay,
    State;
defer(Delay, State) ->
    logger:warning(#{event => reconcile_deferred, retry_in_ms => Delay}),
    State#{deferred := true}.

%%% Draining the queue ---------------------------------------------------------------------

-spec do_work(state()) -> state().
do_work(#{current := {Room, [User | Rest]}, cfg := Cfg} = State) ->
    case member_unit(Cfg, Room, User) of
        {done, Outcome} ->
            Next =
                case Rest of
                    [] -> State#{current := none};
                    _ -> State#{current := {Room, Rest}}
                end,
            ensure_work(?PAUSE_MS, count(Outcome, succeeded(Next)));
        retry ->
            retry_unit({room, Room}, State)
    end;
do_work(#{current := {_Room, []}} = State) ->
    do_work(State#{current := none});
do_work(#{current := none, queue := Queue} = State) ->
    case queue:out(Queue) of
        {empty, _} ->
            finish(State);
        {{value, Unit}, Rest} ->
            #{queued := Queued, qlen := Len} = State,
            Popped = State#{
                queue := Rest, queued := maps:remove(unit_key(Unit), Queued), qlen := Len - 1
            },
            start_unit(Unit, Popped)
    end.

-spec start_unit(unit(), state()) -> state().
start_unit({room, Room}, State) ->
    start_room(Room, State);
start_unit({expire, User, Room, Cutoff} = Unit, #{cfg := Cfg} = State) ->
    case expire_unit(Cfg, User, Room, Cutoff) of
        {done, Outcome} -> ensure_work(?PAUSE_MS, ebump(Outcome, succeeded(State)));
        retry -> retry_unit(Unit, State)
    end.

-spec start_room(binary(), state()) -> state().
start_room(Room, #{cfg := #{admin := Admin, muc_domain := MucDomain}} = State) ->
    case geo_room_name:is_room_jid(Room, MucDomain) of
        false ->
            ensure_work(0, State);
        true ->
            case with_timeout(deadline(?MAX_CALL_MS)) of
                {error, unavailable} ->
                    retry_unit({room, Room}, State);
                {ok, Timeout} ->
                    list_members_result(
                        geo_xmpp_admin:list_members(Admin, Room, Timeout), Room, State
                    )
            end
    end.

-spec list_members_result({ok, [binary()]} | {error, term()}, binary(), state()) -> state().
list_members_result({ok, Jids}, Room, #{cfg := Cfg} = State) ->
    case [J || J <- Jids, is_pseudonym(J, Cfg)] of
        [] -> ensure_work(?PAUSE_MS, succeeded(State));
        Members -> ensure_work(?PAUSE_MS, succeeded(State#{current := {Room, Members}}))
    end;
list_members_result({error, room_not_found}, _Room, State) ->
    %% Not loaded (any more): its memberships are inert and handled when it is loaded.
    ensure_work(?PAUSE_MS, succeeded(State));
list_members_result({error, unavailable}, Room, State) ->
    retry_unit({room, Room}, State);
list_members_result({error, Reason}, _Room, State) ->
    logger:warning(#{event => reconcile_failed, step => list_members, reason => Reason}),
    ensure_work(?PAUSE_MS, bump(failed, succeeded(State))).

%% The unit goes back to the front of the queue; retry after the backoff.
-spec retry_unit(unit(), state()) -> state().
retry_unit(Unit, #{attempt := Attempt} = State) ->
    Next = Attempt + 1,
    Delay = backoff_ms(Next),
    Requeued = enqueue_front(Unit, State#{current := none}),
    Deferred = defer(Delay, Requeued),
    arm_work(Delay, Deferred#{attempt := Next}).

-spec succeeded(state()) -> state().
succeeded(State) ->
    State#{attempt := 0, deferred := false}.

%% The queue is empty: a sweep ends with one summary line (on-load reconciles log nothing) and
%% arms the next periodic sweep; expiry checks end with one summary line if any did something.
-spec finish(state()) -> state().
finish(State) ->
    finish_expiry(finish_sweep(State)).

-spec finish_sweep(state()) -> state().
finish_sweep(#{sweeping := false} = State) ->
    State#{full_logged := false};
finish_sweep(
    #{counts := Counts, waiters := Waiters, cfg := #{sweep_interval_ms := Interval}} = State
) ->
    logger:notice(Counts#{event => reconcile_done}),
    _ = [gen_server:reply(From, {ok, Counts}) || From <- Waiters],
    Done = State#{sweeping := false, waiters := [], counts := zero_counts(), full_logged := false},
    arm_list_if_idle(Interval, Done).

-spec finish_expiry(state()) -> state().
finish_expiry(#{ecounts := Counts, ewaiters := Waiters} = State) ->
    #{expired := E, kept := K, failed := F, busy := B, skipped := S} = Counts,
    case E + K + F + B + S > 0 of
        true -> logger:notice(Counts#{event => membership_expiry_done});
        false -> ok
    end,
    _ = [gen_server:reply(From, {ok, Counts}) || From <- Waiters],
    State#{ecounts := zero_ecounts(), ewaiters := []}.

%%% Expiry tick ----------------------------------------------------------------------------

%% Queue the expiry checks of this tick (at most ?MAX_EXPIRY_PER_TICK units) and re-arm. Rows
%% over the cap come first, as forced units; then rows idle for the whole window or with
%% pending revokes.
-spec do_tick(state()) -> state().
do_tick(#{cfg := #{expiry_ms := Window, expiry_tick_ms := Tick, max_rows := MaxRows}} = State) ->
    Cutoff = erlang:monotonic_time(millisecond) - Window,
    Size = geo_membership:size(),
    Forced =
        case Size > MaxRows of
            true ->
                logger:warning(#{event => membership_table_full, rows => Size, max_rows => MaxRows}),
                geo_membership:oldest(min(Size - MaxRows, ?MAX_EXPIRY_PER_TICK));
            false ->
                []
        end,
    Room = ?MAX_EXPIRY_PER_TICK - length(Forced),
    Stale =
        case Room > 0 of
            true -> geo_membership:expiry_candidates(Cutoff, Room);
            false -> []
        end,
    Units =
        [{expire, U, R, force} || {U, R} <- Forced] ++
            [{expire, U, R, Cutoff} || {U, R} <- Stale],
    ensure_work(0, arm_tick(Tick, enqueue_all(Units, State))).

%%% One tracked membership -----------------------------------------------------------------

%% Under the user's lock, released on every path.
-spec expire_unit(cfg(), binary(), binary(), integer() | force) ->
    {done, expiry_outcome()} | retry.
expire_unit(Cfg, User, Room, Cutoff) ->
    Deadline = erlang:monotonic_time(millisecond) + ?UNIT_DEADLINE_MS,
    case geo_membership:acquire(User, Deadline) of
        {error, busy} ->
            {done, busy};
        ok ->
            try
                expire_locked(Cfg, User, Room, Cutoff, Deadline)
            catch
                Class:_Reason ->
                    %% Class only: the reason can embed a JID.
                    logger:warning(#{event => reconcile_failed, step => expire, reason => Class}),
                    {done, failed}
            after
                geo_membership:release(User)
            end
    end.

-spec expire_locked(cfg(), binary(), binary(), integer() | force, integer()) ->
    {done, expiry_outcome()} | retry.
expire_locked(Cfg, User, Room, Cutoff, Deadline) ->
    case with_timeout(Deadline) of
        %% The lock was granted late: no time for an admin call, not a MongooseIM failure.
        {error, unavailable} ->
            {done, busy};
        {ok, _} ->
            Entry = geo_membership:entry(User),
            case expire_precheck(Entry, Room, Cutoff) of
                gone ->
                    {done, gone};
                Check ->
                    {ok, #{pending := Pending}} = Entry,
                    case retry_pending(Cfg, User, Pending, Deadline) of
                        unavailable -> retry;
                        PendingOk -> expire_check(Check, PendingOk, Cfg, User, Room, Deadline)
                    end
            end
    end.

%% ok: every pending room was revoked and pruned; failed: some stay pending.
-spec retry_pending(cfg(), binary(), [binary()], integer()) -> ok | failed | unavailable.
retry_pending(_Cfg, _User, [], _Deadline) ->
    ok;
retry_pending(Cfg, User, Pending, Deadline) ->
    Ctx = revoke_ctx(Cfg, Deadline),
    {Revoked, Result} = revoke_pending(Ctx, User, Pending, [], ok),
    _ = geo_membership:prune_pending(User, Revoked),
    Result.

-spec revoke_pending(geo_room_access:ctx(), binary(), [binary()], [binary()], ok | failed) ->
    {[binary()], ok | failed | unavailable}.
revoke_pending(_Ctx, _User, [], Revoked, Result) ->
    {Revoked, Result};
revoke_pending(Ctx, User, [Room | Rest], Revoked, Result) ->
    case geo_room_access:revoke(Ctx, Room, User) of
        ok -> revoke_pending(Ctx, User, Rest, [Room | Revoked], Result);
        {error, unavailable} -> {Revoked, unavailable};
        {error, _} -> revoke_pending(Ctx, User, Rest, Revoked, failed)
    end.

-spec expire_check(precheck(), ok | failed, cfg(), binary(), binary(), integer()) ->
    {done, expiry_outcome()} | retry.
expire_check(fresh, ok, _Cfg, _User, _Room, _Deadline) ->
    {done, fresh};
expire_check(fresh, failed, _Cfg, _User, _Room, _Deadline) ->
    {done, failed};
expire_check(check, PendingOk, Cfg, User, Room, Deadline) ->
    case read_occupancy(Cfg, Room, User, Deadline) of
        unavailable ->
            retry;
        {error, Reason} ->
            logger:warning(#{
                event => reconcile_failed, step => list_occupants, reason => Reason
            }),
            expire_act(expire_verdict(unknown), PendingOk, Cfg, User, Room, Deadline);
        Known ->
            expire_act(expire_verdict(Known), PendingOk, Cfg, User, Room, Deadline)
    end.

-spec expire_act(verdict(), ok | failed, cfg(), binary(), binary(), integer()) ->
    {done, expiry_outcome()} | retry.
expire_act(keep, _PendingOk, _Cfg, User, Room, _Deadline) ->
    case geo_membership:refresh(User, Room) of
        ok -> {done, kept};
        {error, changed} -> {done, gone};
        {error, unavailable} -> {done, failed}
    end;
expire_act(skip, _PendingOk, _Cfg, _User, _Room, _Deadline) ->
    {done, skipped};
expire_act(forget, PendingOk, _Cfg, User, Room, _Deadline) ->
    %% Not loaded: nothing to revoke now; the inert membership is handled when the room loads.
    forgotten(PendingOk, User, Room);
expire_act(revoke, PendingOk, Cfg, User, Room, Deadline) ->
    case geo_room_access:revoke(revoke_ctx(Cfg, Deadline), Room, User) of
        ok -> forgotten(PendingOk, User, Room);
        {error, unavailable} -> retry;
        {error, _} -> {done, failed}
    end.

%% The row goes only when nothing is left pending; otherwise the next tick retries.
-spec forgotten(ok | failed, binary(), binary()) -> {done, expired | failed}.
forgotten(failed, _User, _Room) ->
    {done, failed};
forgotten(ok, User, Room) ->
    case geo_membership:forget(User, Room) of
        ok -> {done, expired};
        {error, changed} -> {done, expired};
        {error, unavailable} -> {done, failed}
    end.

%%% One member -----------------------------------------------------------------------------

%% Under the user's lock, released on every path.
-spec member_unit(cfg(), binary(), binary()) -> {done, outcome()} | retry.
member_unit(Cfg, Room, User) ->
    Deadline = erlang:monotonic_time(millisecond) + ?UNIT_DEADLINE_MS,
    case geo_membership:acquire(User, Deadline) of
        {error, busy} ->
            {done, busy};
        ok ->
            try
                locked_unit(Cfg, Room, User, Deadline)
            catch
                Class:_Reason ->
                    %% Class only: the reason can embed a JID.
                    logger:warning(#{event => reconcile_failed, step => unit, reason => Class}),
                    {done, failed}
            after
                geo_membership:release(User)
            end
    end.

-spec locked_unit(cfg(), binary(), binary(), integer()) -> {done, outcome()} | retry.
locked_unit(Cfg, Room, User, Deadline) ->
    case with_timeout(Deadline) of
        %% The lock was granted late: no time for an admin call, not a MongooseIM failure.
        {error, unavailable} ->
            {done, busy};
        {ok, _} ->
            Tracked = geo_membership:current(User),
            case occupancy(Tracked, Cfg, Room, User, Deadline) of
                unavailable ->
                    retry;
                Occupant ->
                    act(decide(Tracked, Room, Occupant), Tracked, Cfg, Room, User, Deadline)
            end
    end.

%% Read right before deciding; only needed for a user geo_membership does not track.
-spec occupancy({ok, binary()} | none, cfg(), binary(), binary(), integer()) ->
    boolean() | unknown | unavailable.
occupancy({ok, _}, _Cfg, _Room, _User, _Deadline) ->
    unknown;
occupancy(none, Cfg, Room, User, Deadline) ->
    case read_occupancy(Cfg, Room, User, Deadline) of
        {error, Reason} ->
            logger:warning(#{
                event => reconcile_failed, step => list_occupants, reason => Reason
            }),
            unknown;
        room_not_found ->
            logger:warning(#{
                event => reconcile_failed, step => list_occupants, reason => room_not_found
            }),
            unknown;
        Other ->
            Other
    end.

%% One listRoomUsers call: is User an occupant of Room right now?
-spec read_occupancy(cfg(), binary(), binary(), integer()) ->
    boolean() | room_not_found | unavailable | {error, term()}.
read_occupancy(#{admin := Admin}, Room, User, Deadline) ->
    case with_timeout(Deadline) of
        {error, unavailable} ->
            unavailable;
        {ok, Timeout} ->
            case geo_xmpp_admin:list_occupants(Admin, Room, Timeout) of
                {ok, Occupants} -> lists:member(User, Occupants);
                {error, unavailable} -> unavailable;
                {error, room_not_found} -> room_not_found;
                {error, Reason} -> {error, Reason}
            end
    end.

-spec act(action(), {ok, binary()} | none, cfg(), binary(), binary(), integer()) ->
    {done, outcome()} | retry.
act(keep, _Tracked, _Cfg, _Room, _User, _Deadline) ->
    {done, kept};
act(skip, _Tracked, _Cfg, _Room, _User, _Deadline) ->
    {done, skipped};
act(adopt, _Tracked, _Cfg, Room, User, _Deadline) ->
    case geo_membership:adopt(User, Room) of
        ok ->
            {done, adopted};
        {error, exists} ->
            {done, kept};
        {error, Reason} ->
            logger:warning(#{event => reconcile_failed, step => adopt, reason => Reason}),
            {done, failed}
    end;
act(revoke, Tracked, Cfg, Room, User, Deadline) ->
    case geo_room_access:revoke(revoke_ctx(Cfg, Deadline), Room, User) of
        ok ->
            {done, revoked};
        {error, Reason} ->
            %% A tracked user keeps the room as pending: the next locate retries it.
            _ = pending(Tracked, User, Room),
            case Reason of
                unavailable -> retry;
                _ -> {done, failed}
            end
    end.

-spec revoke_ctx(cfg(), integer()) -> geo_room_access:ctx().
revoke_ctx(
    #{admin := Admin, xmpp_domain := Domain, muc_domain := MucDomain, room_owner := Owner},
    Deadline
) ->
    #{
        admin => Admin,
        xmpp_domain => Domain,
        muc_domain => MucDomain,
        room_owner => Owner,
        deadline => Deadline
    }.

-spec pending({ok, binary()} | none, binary(), binary()) -> ok | {error, unavailable}.
pending({ok, _}, User, Room) -> geo_membership:requeue(User, [Room]);
pending(none, _User, _Room) -> ok.

%%% Queue ----------------------------------------------------------------------------------

%% Valid units only (cell rooms of the MUC domain; expire units also need a pseudonymous user);
%% deduplicated by key, the first queued wins; at most ?MAX_QUEUE queued. Anything beyond is
%% dropped with one warning per full-queue streak.
-spec enqueue_all([unit()], state()) -> state().
enqueue_all(Units, #{cfg := Cfg} = State) ->
    {Added, Dropped} = lists:foldl(
        fun(Unit, {S, Drop}) ->
            #{queued := Queued, qlen := Len, queue := Queue} = S,
            Key = unit_key(Unit),
            case valid_unit(Unit, Cfg) andalso not maps:is_key(Key, Queued) of
                false ->
                    {S, Drop};
                true when Len >= ?MAX_QUEUE ->
                    {S, Drop + 1};
                true ->
                    {
                        S#{
                            queue := queue:in(Unit, Queue),
                            queued := Queued#{Key => true},
                            qlen := Len + 1
                        },
                        Drop
                    }
            end
        end,
        {State, 0},
        Units
    ),
    note_dropped(Dropped, Added).

-spec valid_unit(unit(), cfg()) -> boolean().
valid_unit({room, Room}, #{muc_domain := MucDomain}) ->
    geo_room_name:is_room_jid(Room, MucDomain);
valid_unit({expire, User, Room, _Cutoff}, #{muc_domain := MucDomain} = Cfg) ->
    geo_room_name:is_room_jid(Room, MucDomain) andalso is_pseudonym(User, Cfg).

-spec unit_key(unit()) -> unit_key().
unit_key({room, Room}) -> {room, Room};
unit_key({expire, User, Room, _Cutoff}) -> {expire, User, Room}.

-spec note_dropped(non_neg_integer(), state()) -> state().
note_dropped(0, State) ->
    State;
note_dropped(_Dropped, #{full_logged := true} = State) ->
    State;
note_dropped(Dropped, State) ->
    logger:warning(#{event => reconcile_queue_full, dropped => Dropped}),
    State#{full_logged := true}.

-spec enqueue_front(unit(), state()) -> state().
enqueue_front(Unit, #{queued := Queued, qlen := Len, queue := Queue} = State) ->
    Key = unit_key(Unit),
    case maps:is_key(Key, Queued) of
        true ->
            State;
        false ->
            State#{
                queue := queue:in_r(Unit, Queue), queued := Queued#{Key => true}, qlen := Len + 1
            }
    end.

%%% Timers ---------------------------------------------------------------------------------

-spec arm_list(non_neg_integer(), state()) -> state().
arm_list(Delay, #{list_t := Old} = State) ->
    cancel(Old),
    {Ref, Tags} = arm(list, Delay, State),
    State#{list_t := Ref, tags := Tags}.

%% A requested sweep (geo_membership restarted): pull an armed periodic timer forward to Delay,
%% whatever `attempt` is (it is shared with unit backoff; if MongooseIM is down the sweep just
%% defers with its own backoff). A shorter timer and a timer already fired are left alone.
-spec arm_list_soon(non_neg_integer(), state()) -> state().
arm_list_soon(Delay, #{list_t := Ref} = State) when is_reference(Ref) ->
    case erlang:read_timer(Ref) of
        Left when is_integer(Left), Left > Delay -> arm_list(Delay, State);
        _ -> State
    end;
arm_list_soon(Delay, State) ->
    arm_list(Delay, State).

-spec arm_list_if_idle(non_neg_integer(), state()) -> state().
arm_list_if_idle(_Delay, #{list_t := Ref} = State) when is_reference(Ref) -> State;
arm_list_if_idle(Delay, State) -> arm_list(Delay, State).

%% Arm the next work step unless one is already armed (a backoff in progress is not shortened).
-spec ensure_work(non_neg_integer(), state()) -> state().
ensure_work(_Delay, #{work_t := Ref} = State) when is_reference(Ref) -> State;
ensure_work(Delay, State) -> arm_work(Delay, State).

-spec arm_work(non_neg_integer(), state()) -> state().
arm_work(Delay, #{work_t := Old} = State) ->
    cancel(Old),
    {Ref, Tags} = arm(work, Delay, State),
    State#{work_t := Ref, tags := Tags}.

-spec arm_tick(pos_integer(), state()) -> state().
arm_tick(Delay, #{tick_t := Old} = State) ->
    cancel(Old),
    {Ref, Tags} = arm(tick, Delay, State),
    State#{tick_t := Ref, tags := Tags}.

%% Every armed timer's message carries a fresh tag; a message whose tag is no longer the
%% current one (the timer was re-armed after the message was already sent) is ignored.
-spec arm(timer_kind(), non_neg_integer(), state()) ->
    {reference(), #{timer_kind() => reference()}}.
arm(Kind, Delay, #{tags := Tags}) ->
    Tag = make_ref(),
    {erlang:send_after(Delay, self(), {timer, Kind, Tag}), Tags#{Kind => Tag}}.

-spec cancel(undefined | reference()) -> ok.
cancel(undefined) ->
    ok;
cancel(Ref) ->
    _ = erlang:cancel_timer(Ref),
    ok.

%%% Internals ------------------------------------------------------------------------------

%% Any unexpected failure becomes a bare atom: an exit reason carrying the arguments or the
%% stack could embed a JID or a room (never logged, see the module comment).
-spec guarded(fun(() -> Result)) -> Result when Result :: term().
guarded(Fun) ->
    try
        Fun()
    catch
        _:_ -> exit(reconcile_failed)
    end.

-spec zero_counts() -> counts().
zero_counts() ->
    #{
        rooms => 0,
        members => 0,
        kept => 0,
        adopted => 0,
        revoked => 0,
        failed => 0,
        busy => 0,
        skipped => 0
    }.

-spec zero_ecounts() -> expiry_counts().
zero_ecounts() ->
    #{expired => 0, kept => 0, fresh => 0, gone => 0, failed => 0, busy => 0, skipped => 0}.

-spec ebump(expiry_outcome(), state()) -> state().
ebump(Outcome, #{ecounts := Counts} = State) ->
    State#{ecounts := Counts#{Outcome := maps:get(Outcome, Counts) + 1}}.

%% Every processed member counts once under `members` and once under its outcome.
-spec count(outcome(), state()) -> state().
count(Outcome, State) ->
    bump(Outcome, bump(members, State)).

-spec bump(members | outcome(), state()) -> state().
bump(Key, #{counts := Counts} = State) ->
    State#{counts := Counts#{Key := maps:get(Key, Counts) + 1}}.

-spec deadline(pos_integer()) -> integer().
deadline(Ms) ->
    erlang:monotonic_time(millisecond) + Ms.

%% Timeout for one admin call: min(5000, time left); below the minimum no call is made.
-spec with_timeout(integer()) -> {ok, pos_integer()} | {error, unavailable}.
with_timeout(Deadline) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    case Left < ?MIN_CALL_MS of
        true -> {error, unavailable};
        false -> {ok, min(?MAX_CALL_MS, Left)}
    end.

-spec owner_bare(cfg()) -> binary().
owner_bare(#{room_owner := Owner, xmpp_domain := Domain}) ->
    <<Owner/binary, "@", Domain/binary>>.

%% u + 32 lowercase hex @ the XMPP domain, and never the room owner.
-spec is_pseudonym(binary(), cfg()) -> boolean().
is_pseudonym(Jid, #{xmpp_domain := Domain, room_owner := Owner}) ->
    case binary:split(Jid, <<"@">>) of
        [Local, Domain] -> Local =/= Owner andalso geo_auth:valid_sub(Local);
        _ -> false
    end.
