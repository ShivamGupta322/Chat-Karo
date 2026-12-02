%% Membership reconciliation (ADR-022): after a geo_service restart, a geo_membership restart or
%% whenever geo_service loads a cell room, make sure no user stays a `member` of a cell room
%% they are not tracked in, except users who are in that room right now (they are adopted as
%% "current" there, so their next move revokes it through the normal ADR-021 path).
%%
%% One supervised gen_server with one FIFO, deduplicated queue of room JIDs. Producers:
%%   - a sweep: listRooms (loaded rooms only, as the room owner) -> every cell room is enqueued;
%%   - room_loaded/1, cast by geo_room_access:load_room/3 every time geo_service loads a room;
%%   - request_sweep/0, cast by geo_membership:init/1 (its table is empty again).
%% The queue is drained one admin call ("unit") per `work` message with a short pause, so at most
%% one admin call is in flight and the process never blocks startup or readiness (init/1 only arms
%% a timer). Per member, under that user's lock (geo_membership), decide/3 applies the rule:
%%   tracked here -> keep; tracked elsewhere -> revoke here; untracked + in the room -> adopt;
%%   untracked + not in the room -> revoke; untracked + occupancy unknown -> skip (fail safe).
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
-export([request_sweep/0, room_loaded/1, sweep_now/0]).
-export([decide/3, backoff_ms/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).
-export_type([cfg/0, counts/0]).

-define(UNIT_DEADLINE_MS, 4000).
-define(PAUSE_MS, 20).
-define(MAX_QUEUE, 4096).
-define(BACKOFF_BASE, 5000).
-define(BACKOFF_CAP, 300000).
-define(MAX_CALL_MS, 5000).
-define(MIN_CALL_MS, 250).
-define(SWEEP_NOW_TIMEOUT, 120000).

-type cfg() :: #{
    admin := geo_xmpp_admin:admin(),
    xmpp_domain := binary(),
    muc_domain := binary(),
    room_owner := binary(),
    start_delay_ms := non_neg_integer()
}.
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
    queue := queue:queue(binary()),
    queued := #{binary() => true},
    qlen := non_neg_integer(),
    current := none | {Room :: binary(), Members :: [binary()]},
    attempt := non_neg_integer(),
    sweeping := boolean(),
    counts := counts(),
    list_t := undefined | reference(),
    work_t := undefined | reference(),
    deferred := boolean(),
    full_logged := boolean(),
    waiters := [gen_server:from()]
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

%% 5000, 10000, 20000, ... capped at 300000.
-spec backoff_ms(Attempt :: pos_integer()) -> pos_integer().
backoff_ms(Attempt) when Attempt >= 1 ->
    min(?BACKOFF_CAP, ?BACKOFF_BASE * (1 bsl min(Attempt - 1, 20))).

%%% gen_server -----------------------------------------------------------------------------

%% Only arms a timer: startup and readiness never wait for MongooseIM.
-spec init(cfg()) -> {ok, state()}.
init(#{start_delay_ms := Delay} = Cfg) ->
    State = #{
        cfg => Cfg,
        queue => queue:new(),
        queued => #{},
        qlen => 0,
        current => none,
        attempt => 0,
        sweeping => false,
        counts => zero_counts(),
        list_t => undefined,
        work_t => undefined,
        deferred => false,
        full_logged => false,
        waiters => []
    },
    {ok, arm_list(Delay, State)}.

-spec handle_call(term(), gen_server:from(), state()) ->
    {noreply, state()} | {reply, term(), state()}.
handle_call(sweep_now, From, #{waiters := Waiters} = State) ->
    guarded(fun() ->
        {noreply, arm_list(0, State#{waiters := [From | Waiters]})}
    end);
handle_call(_Request, _From, State) ->
    {reply, {error, unavailable}, State}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(request_sweep, #{cfg := #{start_delay_ms := Delay}} = State) ->
    guarded(fun() -> {noreply, arm_list_if_idle(Delay, State)} end);
handle_cast({room_loaded, Room}, State) ->
    guarded(fun() ->
        {noreply, ensure_work(0, enqueue(Room, State))}
    end);
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({timer, list}, State) ->
    guarded(fun() -> {noreply, do_list(State#{list_t := undefined})} end);
handle_info({timer, work}, State) ->
    guarded(fun() -> {noreply, do_work(State#{work_t := undefined})} end);
handle_info(_Info, State) ->
    {noreply, State}.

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
    Cells = [R || R <- Rooms, is_cell_room(R, MucDomain)],
    Fresh =
        case Sweeping of
            true -> State;
            false -> State#{sweeping := true, counts := zero_counts()}
        end,
    #{counts := Counts1} = Fresh,
    Counts2 = Counts1#{rooms := maps:get(rooms, Counts1) + length(Cells)},
    Enqueued = enqueue_all(Cells, Fresh#{counts := Counts2, attempt := 0, deferred := false}),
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
            retry_room(Room, State)
    end;
do_work(#{current := {_Room, []}} = State) ->
    do_work(State#{current := none});
do_work(#{current := none, queue := Queue} = State) ->
    case queue:out(Queue) of
        {empty, _} ->
            finish(State);
        {{value, Room}, Rest} ->
            #{queued := Queued, qlen := Len} = State,
            Popped = State#{
                queue := Rest, queued := maps:remove(Room, Queued), qlen := Len - 1
            },
            start_room(Room, Popped)
    end.

-spec start_room(binary(), state()) -> state().
start_room(Room, #{cfg := #{admin := Admin, muc_domain := MucDomain}} = State) ->
    case is_cell_room(Room, MucDomain) of
        false ->
            ensure_work(0, State);
        true ->
            case with_timeout(deadline(?MAX_CALL_MS)) of
                {error, unavailable} ->
                    retry_room(Room, State);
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
    retry_room(Room, State);
list_members_result({error, Reason}, _Room, State) ->
    logger:warning(#{event => reconcile_failed, step => list_members, reason => Reason}),
    ensure_work(?PAUSE_MS, bump(failed, succeeded(State))).

%% The room goes back to the front of the queue; retry after the backoff.
-spec retry_room(binary(), state()) -> state().
retry_room(Room, #{attempt := Attempt} = State) ->
    Next = Attempt + 1,
    Delay = backoff_ms(Next),
    Requeued = enqueue_front(Room, State#{current := none}),
    Deferred = defer(Delay, Requeued),
    arm_work(Delay, Deferred#{attempt := Next}).

-spec succeeded(state()) -> state().
succeeded(State) ->
    State#{attempt := 0, deferred := false}.

%% The queue is empty: a sweep ends with one summary line; on-load reconciles log nothing.
-spec finish(state()) -> state().
finish(#{sweeping := false} = State) ->
    State#{full_logged := false};
finish(#{counts := Counts, waiters := Waiters} = State) ->
    logger:notice(Counts#{event => reconcile_done}),
    _ = [gen_server:reply(From, {ok, Counts}) || From <- Waiters],
    State#{sweeping := false, waiters := [], counts := zero_counts(), full_logged := false}.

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
    Tracked = geo_membership:current(User),
    case occupancy(Tracked, Cfg, Room, User, Deadline) of
        unavailable ->
            retry;
        Occupant ->
            act(decide(Tracked, Room, Occupant), Tracked, Cfg, Room, User, Deadline)
    end.

%% Read right before deciding; only needed for a user geo_membership does not track.
-spec occupancy({ok, binary()} | none, cfg(), binary(), binary(), integer()) ->
    boolean() | unknown | unavailable.
occupancy({ok, _}, _Cfg, _Room, _User, _Deadline) ->
    unknown;
occupancy(none, #{admin := Admin}, Room, User, Deadline) ->
    case with_timeout(Deadline) of
        {error, unavailable} ->
            unavailable;
        {ok, Timeout} ->
            case geo_xmpp_admin:list_occupants(Admin, Room, Timeout) of
                {ok, Occupants} ->
                    lists:member(User, Occupants);
                {error, unavailable} ->
                    unavailable;
                {error, Reason} ->
                    logger:warning(#{
                        event => reconcile_failed, step => list_occupants, reason => Reason
                    }),
                    unknown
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
    #{admin := Admin, xmpp_domain := Domain, muc_domain := MucDomain, room_owner := Owner} = Cfg,
    Ctx = #{
        admin => Admin,
        xmpp_domain => Domain,
        muc_domain => MucDomain,
        room_owner => Owner,
        deadline => Deadline
    },
    case geo_room_access:revoke(Ctx, Room, User) of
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

-spec pending({ok, binary()} | none, binary(), binary()) -> ok | {error, unavailable}.
pending({ok, _}, User, Room) -> geo_membership:requeue(User, [Room]);
pending(none, _User, _Room) -> ok.

%%% Queue ----------------------------------------------------------------------------------

-spec enqueue(binary(), state()) -> state().
enqueue(Room, State) ->
    enqueue_all([Room], State).

%% Cell rooms of the MUC domain only; deduplicated; at most ?MAX_QUEUE queued. Anything beyond
%% is dropped with one warning per full-queue streak.
-spec enqueue_all([binary()], state()) -> state().
enqueue_all(Rooms, #{cfg := #{muc_domain := MucDomain}} = State) ->
    {Added, Dropped} = lists:foldl(
        fun(Room, {S, Drop}) ->
            #{queued := Queued, qlen := Len, queue := Queue} = S,
            case is_cell_room(Room, MucDomain) andalso not maps:is_key(Room, Queued) of
                false ->
                    {S, Drop};
                true when Len >= ?MAX_QUEUE ->
                    {S, Drop + 1};
                true ->
                    {
                        S#{
                            queue := queue:in(Room, Queue),
                            queued := Queued#{Room => true},
                            qlen := Len + 1
                        },
                        Drop
                    }
            end
        end,
        {State, 0},
        Rooms
    ),
    note_dropped(Dropped, Added).

-spec note_dropped(non_neg_integer(), state()) -> state().
note_dropped(0, State) ->
    State;
note_dropped(_Dropped, #{full_logged := true} = State) ->
    State;
note_dropped(Dropped, State) ->
    logger:warning(#{event => reconcile_queue_full, dropped => Dropped}),
    State#{full_logged := true}.

-spec enqueue_front(binary(), state()) -> state().
enqueue_front(Room, #{queued := Queued, qlen := Len, queue := Queue} = State) ->
    case maps:is_key(Room, Queued) of
        true ->
            State;
        false ->
            State#{
                queue := queue:in_r(Room, Queue), queued := Queued#{Room => true}, qlen := Len + 1
            }
    end.

%%% Timers ---------------------------------------------------------------------------------

-spec arm_list(non_neg_integer(), state()) -> state().
arm_list(Delay, #{list_t := Old} = State) ->
    cancel(Old),
    State#{list_t := erlang:send_after(Delay, self(), {timer, list})}.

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
    State#{work_t := erlang:send_after(Delay, self(), {timer, work})}.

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

%% Only rooms of the MUC domain whose local part is a cell room id (never the lobby).
-spec is_cell_room(term(), binary()) -> boolean().
is_cell_room(RoomJid, MucDomain) when is_binary(RoomJid) ->
    case binary:split(RoomJid, <<"@">>) of
        [Local, MucDomain] ->
            case geo_cell:parse_room_id(Local) of
                {ok, _Cell} -> true;
                {error, _} -> false
            end;
        _ ->
            false
    end;
is_cell_room(_, _) ->
    false.

%% u + 32 lowercase hex @ the XMPP domain, and never the room owner.
-spec is_pseudonym(binary(), cfg()) -> boolean().
is_pseudonym(Jid, #{xmpp_domain := Domain, room_owner := Owner}) ->
    case binary:split(Jid, <<"@">>) of
        [Local, Domain] -> Local =/= Owner andalso geo_auth:valid_sub(Local);
        _ -> false
    end.
