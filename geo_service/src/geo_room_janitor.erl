%% Idle room retirement (slice 4d-1, ADR-028; one supervised worker, no per-cell processes: ADR-025).
%%
%% Every `interval_ms` (default 10 min) this process asks Mongo for at most ?BATCH rooms whose
%% `lastActiveAt` is older than `idle_ms` (default 24 h; the lastActiveAt index) and retires them one
%% at a time, ?GAP_MS apart:
%%   1. occupants: anyone (other than the room owner) in the room -> touch lastActiveAt and keep
%%      it (`occupied`); a room that is not loaded has no occupants;
%%   2. claim: delete the rooms document only if it is still idle (`not_idle` when a locate touched
%%      it in between: `touched`);
%%   3. deleteRoom in MongooseIM (loading the room first when it is not loaded); this also deletes
%%      the room's affiliations and its MAM archive. If it fails, the document is put back unchanged
%%      so the next pass retries (`failed`).
%% Deleting the document first means a revoke that finds the room unloaded and the document gone
%% treats the revoke as done instead of loading the room again (geo_room_access, ADR-028), and a
%% locate that arrives during the retirement recreates the document (touch_room) and then the room
%% (the grant slow path).
%%
%% Tracker rows (geo_membership) are not touched: a row whose current room is retired is forgotten
%% by the expiry tick (an unloaded room is forgotten without loading it, ADR-027), and a pending
%% revoke of a retired room now succeeds (above).
%%
%% Ops hook: run_now(IdleMs) runs one pass with that idle window and answers the counts.
%%
%% Privacy: rooms hold no location and their names are opaque (ADR-023), but like the rest of
%% geo_service this process never logs a room or a user: events carry atoms and integers only,
%% format_status/1 reduces the state to counts, and callbacks exit with a bare atom.
-module(geo_room_janitor).
-behaviour(gen_server).

-export([start_link/1, run_now/1, cutoff/2, verdict/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).
-export_type([cfg/0, counts/0]).

-define(BATCH, 50).
-define(GAP_MS, 20).
-define(ROOM_DEADLINE_MS, 15000).
-define(RUN_NOW_TIMEOUT, 600000).

-type cfg() :: #{
    admin := geo_xmpp_admin:admin(),
    xmpp_domain := binary(),
    muc_domain := binary(),
    room_owner := binary(),
    idle_ms := pos_integer(),
    interval_ms := pos_integer()
}.
-type result() :: retired | occupied | touched | failed.
-type counts() :: #{result() => non_neg_integer()}.
-type pass() :: #{cutoff := erlang:timestamp(), queue := [geo_store:room()], counts := counts()}.
-type state() :: #{
    cfg := cfg(),
    tag := reference(),
    pass := idle | pass(),
    waiters := [gen_server:from()]
}.

-spec start_link(cfg()) -> gen_server:start_ret().
start_link(Cfg) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Cfg, []).

%% One pass now with the given idle window (a pass already running is waited for instead).
-spec run_now(IdleMs :: non_neg_integer()) -> {ok, counts()} | {error, unavailable}.
run_now(IdleMs) when is_integer(IdleMs), IdleMs >= 0 ->
    try gen_server:call(?MODULE, {run_now, IdleMs}, ?RUN_NOW_TIMEOUT) of
        {ok, Counts} -> {ok, Counts};
        _ -> {error, unavailable}
    catch
        exit:_ -> {error, unavailable}
    end.

%% The wall-clock instant IdleMs before NowUs (microseconds), as a Mongo timestamp.
-spec cutoff(NowUs :: integer(), IdleMs :: non_neg_integer()) -> erlang:timestamp().
cutoff(NowUs, IdleMs) ->
    Us = max(0, NowUs - IdleMs * 1000),
    {Us div 1000000000000, (Us div 1000000) rem 1000000, Us rem 1000000}.

%% Pure: what to do after each step. occupants -> keep or claim; claim -> delete or stop.
-spec verdict(
    occupants | claim | delete,
    term(),
    geo_store:room()
) -> {next, claim | delete} | {done, result()}.
verdict(occupants, {ok, []}, _Room) -> {next, claim};
verdict(occupants, {ok, [_ | _]}, _Room) -> {done, occupied};
verdict(occupants, {error, _}, _Room) -> {done, failed};
verdict(claim, ok, _Room) -> {next, delete};
verdict(claim, not_idle, _Room) -> {done, touched};
verdict(claim, {error, _}, _Room) -> {done, failed};
verdict(delete, ok, _Room) -> {done, retired};
verdict(delete, {error, _}, _Room) -> {done, failed}.

%%% gen_server ---------------------------------------------------------------------------------

-spec init(cfg()) -> {ok, state()}.
init(#{interval_ms := Interval} = Cfg) ->
    {ok, arm(Interval, #{cfg => Cfg, tag => make_ref(), pass => idle, waiters => []})}.

-spec handle_call(term(), gen_server:from(), state()) ->
    {noreply, state()} | {reply, {error, unavailable}, state()}.
handle_call({run_now, IdleMs}, From, #{pass := idle, waiters := Waiters} = State) ->
    guarded(fun() -> {noreply, start_pass(IdleMs, State#{waiters := [From | Waiters]})} end);
handle_call({run_now, _IdleMs}, From, #{waiters := Waiters} = State) ->
    {noreply, State#{waiters := [From | Waiters]}};
handle_call(_Request, _From, State) ->
    {reply, {error, unavailable}, State}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({tick, Tag}, #{tag := Tag, pass := idle, cfg := #{idle_ms := IdleMs}} = State) ->
    guarded(fun() -> {noreply, start_pass(IdleMs, State)} end);
handle_info(next, #{pass := #{queue := []} = Pass} = State) ->
    guarded(fun() -> {noreply, finish(Pass, State)} end);
handle_info(next, #{pass := #{queue := [Room | Rest], cutoff := Cutoff, counts := Counts}} = State) ->
    guarded(fun() ->
        Result = retire(Room, Cutoff, maps:get(cfg, State)),
        _ = erlang:send_after(?GAP_MS, self(), next),
        Pass = #{queue => Rest, cutoff => Cutoff, counts => bump(Result, Counts)},
        {noreply, State#{pass := Pass}}
    end);
handle_info(_Info, State) ->
    %% A stale tick (re-armed timer) or a stray message.
    {noreply, State}.

-spec format_status(map()) -> map().
format_status(Status) ->
    maps:map(
        fun
            (message, _) ->
                redacted;
            (reason, _) ->
                redacted;
            (log, _) ->
                [];
            (state, #{pass := idle, waiters := W}) ->
                #{pass => idle, waiters => length(W)};
            (state, #{pass := #{queue := Q, counts := C}, waiters := W}) ->
                #{queued => length(Q), counts => C, waiters => length(W)};
            (state, _) ->
                redacted;
            (_, V) ->
                V
        end,
        Status
    ).

%%% Internals ----------------------------------------------------------------------------------

-spec start_pass(non_neg_integer(), state()) -> state().
start_pass(IdleMs, State) ->
    Cutoff = cutoff(os:system_time(microsecond), IdleMs),
    case geo_store:idle_rooms(Cutoff, ?BATCH) of
        {ok, Rooms} ->
            self() ! next,
            State#{pass := #{cutoff => Cutoff, queue => Rooms, counts => #{}}};
        {error, mongo_unavailable} ->
            logger:warning(#{event => room_janitor_deferred, reason => mongo_unavailable}),
            reply_all({error, unavailable}, rearm(State))
    end.

-spec finish(pass(), state()) -> state().
finish(#{counts := Counts}, State) ->
    case maps:size(Counts) of
        0 -> ok;
        _ -> logger:notice(maps:merge(#{event => room_janitor_done}, Counts))
    end,
    reply_all({ok, Counts}, rearm(State#{pass := idle})).

-spec retire(geo_store:room(), erlang:timestamp(), cfg()) -> result().
retire(#{id := Id, precision := Precision} = Room, Cutoff, #{muc_domain := Muc} = Cfg) ->
    RoomJid = <<Id/binary, "@", Muc/binary>>,
    Ctx = ctx(Cfg),
    case verdict(occupants, geo_room_access:occupants(Ctx, RoomJid), Room) of
        {done, occupied} ->
            %% Still in use: count it as active so it is not looked at again for idle_ms.
            _ = geo_store:touch_room(Id, Precision),
            occupied;
        {done, Result} ->
            Result;
        {next, claim} ->
            case verdict(claim, geo_store:delete_room_if_idle(Id, Cutoff), Room) of
                {done, Result} ->
                    Result;
                {next, delete} ->
                    case verdict(delete, geo_room_access:delete_room(Ctx, RoomJid), Room) of
                        {done, failed} ->
                            _ = geo_store:restore_room(Room),
                            failed;
                        {done, Result} ->
                            Result
                    end
            end
    end.

-spec ctx(cfg()) -> geo_room_access:ctx().
ctx(#{admin := Admin, xmpp_domain := Domain, muc_domain := Muc, room_owner := Owner}) ->
    #{
        admin => Admin,
        xmpp_domain => Domain,
        muc_domain => Muc,
        room_owner => Owner,
        deadline => erlang:monotonic_time(millisecond) + ?ROOM_DEADLINE_MS
    }.

-spec bump(result(), counts()) -> counts().
bump(Result, Counts) ->
    maps:update_with(Result, fun(N) -> N + 1 end, 1, Counts).

-spec rearm(state()) -> state().
rearm(#{cfg := #{interval_ms := Interval}} = State) ->
    arm(Interval, State).

%% A fresh tag per timer, so the message of a timer armed earlier is ignored.
-spec arm(pos_integer(), state()) -> state().
arm(Ms, State) ->
    Tag = make_ref(),
    _ = erlang:send_after(Ms, self(), {tick, Tag}),
    State#{tag := Tag}.

-spec reply_all({ok, counts()} | {error, unavailable}, state()) -> state().
reply_all(Reply, #{waiters := Waiters} = State) ->
    lists:foreach(fun(From) -> gen_server:reply(From, Reply) end, Waiters),
    State#{waiters := []}.

%% Any unexpected failure becomes a bare atom (an exit reason could embed a room).
-spec guarded(fun(() -> Result)) -> Result when Result :: term().
guarded(Fun) ->
    try
        Fun()
    catch
        _:_ -> exit(room_janitor_failed)
    end.
