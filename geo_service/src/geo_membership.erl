%% Which cell room a user is currently a member of, plus a per-user lock (ADR-021).
%%
%% Rooms are members-only, so "a user is in at most one cell room" means geo_service must revoke
%% the previous room's membership when the user moves. MongooseIM 6.2.1 cannot be asked "which
%% rooms is this user a member of", so geo_service keeps that mapping itself: an ETS table, owned
%% by this supervised gen_server, with rows {UserJid, Current, Pending, ActiveMs}. Pending are
%% rooms whose revoke failed (retried on the user's next locate and by the expiry tick).
%% ActiveMs is the owner's monotonic clock (may be negative) at the last successful locate, at
%% adoption, or at the last expiry check that found the user in the room (ADR-027).
%%
%% This process only stores and guards rows. Ending a membership after a period of inactivity is
%% done by geo_reconcile (its expiry tick reads the table through entry/1, expiry_candidates/2,
%% size/0 and oldest/1, and changes it only through refresh/2, prune_pending/2 and forget/2, all
%% under the user's lock).
%%
%% The same process serialises /api/locate per user: acquire/2 grants a lock (FIFO, at most 4
%% waiters per user, the holder is monitored so a crash releases it). Different users never
%% block each other. All I/O (the admin API calls) is done by the request process; handle_call
%% does only map and ETS work.
%%
%% Privacy: this process's state and messages hold user-to-room links. Nothing here logs
%% either, format_status/1 reduces the state to counts, and every callback converts an
%% unexpected failure into a bare atom exit so that no exit reason can embed a JID or a room.
%% The table is lost on a restart; geo_reconcile (ADR-022) rebuilds it: init/1 asks it for a
%% sweep, which adopts the users who are in a room right now (adopt/2) and revokes the rest.
-module(geo_membership).
-behaviour(gen_server).

-export([start_link/0]).
-export([acquire/2, release/1, settle/2, requeue/2, current/1, adopt/2]).
-export([refresh/2, prune_pending/2, forget/2]).
-export([entry/1, expiry_candidates/2, size/0, oldest/1]).
-export([settle_entry/3, requeue_entry/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).
-export_type([entry/0]).

-define(TABLE, geo_membership).
-define(MAX_WAITERS, 4).
-define(MAX_PENDING, 16).
-define(MIN_CALL_MS, 250).

-type entry() :: #{current := binary(), pending := [binary()], active_ms := integer()}.
-type lock() :: {pid(), reference(), queue:queue({gen_server:from(), pid()})}.
-type state() :: #{locks := #{binary() => lock()}, monitors := #{reference() => binary()}}.

%%% API ------------------------------------------------------------------------------------

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Wait for the user's lock until Deadline (monotonic ms) minus a margin. Any failure to get it
%% is `busy`; a waiter that gave up is removed again.
-spec acquire(UserJid :: binary(), Deadline :: integer()) -> ok | {error, busy}.
acquire(UserJid, Deadline) ->
    Timeout = Deadline - erlang:monotonic_time(millisecond) - ?MIN_CALL_MS,
    case Timeout =< 0 of
        true ->
            {error, busy};
        false ->
            try gen_server:call(?MODULE, {acquire, UserJid, self()}, Timeout) of
                ok -> ok;
                {error, busy} -> {error, busy}
            catch
                exit:{timeout, _} ->
                    gen_server:cast(?MODULE, {cancel, UserJid, self()}),
                    {error, busy};
                exit:_ ->
                    {error, busy}
            end
    end.

%% Ignored unless the calling process holds the user's lock.
-spec release(UserJid :: binary()) -> ok.
release(UserJid) ->
    gen_server:cast(?MODULE, {release, UserJid, self()}).

%% Record Room as the user's current room; returns the rooms to revoke (old current and
%% pending, minus Room).
-spec settle(UserJid :: binary(), Room :: binary()) -> {ok, [binary()]} | {error, unavailable}.
settle(UserJid, Room) ->
    try gen_server:call(?MODULE, {settle, UserJid, Room}) of
        {ok, Revoke} when is_list(Revoke) -> {ok, Revoke};
        _ -> {error, unavailable}
    catch
        exit:_ -> {error, unavailable}
    end.

%% Put rooms whose revoke failed back on the user's pending list.
-spec requeue(UserJid :: binary(), Rooms :: [binary()]) -> ok | {error, unavailable}.
requeue(UserJid, Rooms) ->
    try gen_server:call(?MODULE, {requeue, UserJid, Rooms}) of
        ok -> ok;
        _ -> {error, unavailable}
    catch
        exit:_ -> {error, unavailable}
    end.

%% Record Room as the user's current room only if the user has no row (ADR-022: a user found
%% in a room after a restart). An existing row is never changed.
-spec adopt(UserJid :: binary(), Room :: binary()) -> ok | {error, exists | unavailable}.
adopt(UserJid, Room) ->
    try gen_server:call(?MODULE, {adopt, UserJid, Room}) of
        ok -> ok;
        {error, exists} -> {error, exists};
        _ -> {error, unavailable}
    catch
        exit:_ -> {error, unavailable}
    end.

%% Read in the caller (the table is protected, reads are public).
-spec current(UserJid :: binary()) -> {ok, binary()} | none.
current(UserJid) ->
    try ets:lookup(?TABLE, UserJid) of
        [{UserJid, Current, _Pending, _ActiveMs}] -> {ok, Current};
        _ -> none
    catch
        error:badarg -> none
    end.

%% Whole row, read in the caller.
-spec entry(UserJid :: binary()) -> {ok, entry()} | none.
entry(UserJid) ->
    try ets:lookup(?TABLE, UserJid) of
        [{UserJid, Current, Pending, ActiveMs}] ->
            {ok, #{current => Current, pending => Pending, active_ms => ActiveMs}};
        _ ->
            none
    catch
        error:badarg -> none
    end.

%% The user's current room is Room and it is still the current room: record activity now.
-spec refresh(UserJid :: binary(), Room :: binary()) -> ok | {error, changed | unavailable}.
refresh(UserJid, Room) ->
    call({refresh, UserJid, Room}, [ok, {error, changed}]).

%% Remove rooms whose revoke succeeded from the pending list. No row: no-op.
-spec prune_pending(UserJid :: binary(), Revoked :: [binary()]) -> ok | {error, unavailable}.
prune_pending(UserJid, Revoked) ->
    call({prune_pending, UserJid, Revoked}, [ok]).

%% Delete the row, only if Room is still the current room and nothing is pending.
-spec forget(UserJid :: binary(), Room :: binary()) -> ok | {error, changed | unavailable}.
forget(UserJid, Room) ->
    call({forget, UserJid, Room}, [ok, {error, changed}]).

%% Rows idle since before CutoffMs, or with pending rooms, as {UserJid, Current}; at most Max.
%% A caller read: never raises (the table is gone while the owner restarts: []).
-spec expiry_candidates(CutoffMs :: integer(), Max :: pos_integer()) -> [{binary(), binary()}].
expiry_candidates(CutoffMs, Max) when is_integer(CutoffMs), is_integer(Max), Max > 0 ->
    MatchSpec = [
        {
            {'$1', '$2', '$3', '$4'},
            [{'orelse', {'<', '$4', CutoffMs}, {'=/=', '$3', []}}],
            [{{'$1', '$2'}}]
        }
    ],
    try ets:select(?TABLE, MatchSpec, Max) of
        {Rows, _Continuation} -> Rows;
        '$end_of_table' -> []
    catch
        error:badarg -> []
    end.

-spec size() -> non_neg_integer().
size() ->
    rows().

%% The N rows with the smallest ActiveMs, oldest first, as {UserJid, Current}.
-spec oldest(N :: non_neg_integer()) -> [{binary(), binary()}].
oldest(0) ->
    [];
oldest(N) when is_integer(N), N > 0 ->
    try ets:select(?TABLE, [{{'$1', '$2', '_', '$4'}, [], [{{'$4', '$1', '$2'}}]}]) of
        Rows ->
            Sorted = lists:sort(Rows),
            [{U, R} || {_, U, R} <- lists:sublist(Sorted, N)]
    catch
        error:badarg -> []
    end.

%%% Pure entry logic -----------------------------------------------------------------------

-spec settle_entry(entry() | none, Room :: binary(), NowMs :: integer()) ->
    {entry(), Revoke :: [binary()]}.
settle_entry(none, Room, Now) ->
    {#{current => Room, pending => [], active_ms => Now}, []};
settle_entry(#{current := Room, pending := Pending}, Room, Now) ->
    {#{current => Room, pending => [], active_ms => Now}, Pending};
settle_entry(#{current := Old, pending := Pending}, Room, Now) ->
    {#{current => Room, pending => [], active_ms => Now}, dedupe([Old | Pending]) -- [Room]}.

%% Rooms other than the current one and not already pending are appended; the newest Cap stay.
-spec requeue_entry(entry(), [binary()], Cap :: pos_integer()) ->
    {entry(), Dropped :: non_neg_integer()}.
requeue_entry(#{current := Current, pending := Pending} = Entry, Rooms, Cap) ->
    New = [R || R <- dedupe(Rooms), R =/= Current, not lists:member(R, Pending)],
    All = Pending ++ New,
    Dropped = max(0, length(All) - Cap),
    {Entry#{pending := lists:nthtail(Dropped, All)}, Dropped}.

-spec dedupe([binary()]) -> [binary()].
dedupe(List) ->
    dedupe(List, []).

-spec dedupe([binary()], [binary()]) -> [binary()].
dedupe([], Acc) ->
    lists:reverse(Acc);
dedupe([H | T], Acc) ->
    case lists:member(H, Acc) of
        true -> dedupe(T, Acc);
        false -> dedupe(T, [H | Acc])
    end.

%%% gen_server -----------------------------------------------------------------------------

-spec init([]) -> {ok, state()}.
init([]) ->
    ?TABLE = ets:new(?TABLE, [protected, named_table, set, {read_concurrency, true}]),
    %% The table is empty again: ask the reconciler to rebuild it (ADR-022). A cast to a process
    %% that is not registered yet (first boot) is a silent no-op, so there is no start-order
    %% dependency.
    ok = geo_reconcile:request_sweep(),
    {ok, #{locks => #{}, monitors => #{}}}.

-spec handle_call(term(), gen_server:from(), state()) ->
    {reply, term(), state()} | {noreply, state()}.
handle_call({acquire, User, Pid}, From, State) ->
    guarded(fun() -> do_acquire(User, Pid, From, State) end);
handle_call({settle, User, Room}, _From, State) ->
    guarded(fun() ->
        {Entry, Revoke} = settle_entry(lookup(User), Room, now_ms()),
        true = insert(User, Entry),
        {reply, {ok, Revoke}, State}
    end);
handle_call({adopt, User, Room}, _From, State) ->
    guarded(fun() ->
        {reply, do_adopt(User, Room), State}
    end);
handle_call({requeue, User, Rooms}, _From, State) ->
    guarded(fun() -> {reply, do_requeue(User, Rooms), State} end);
handle_call({refresh, User, Room}, _From, State) ->
    guarded(fun() -> {reply, do_refresh(User, Room), State} end);
handle_call({prune_pending, User, Revoked}, _From, State) ->
    guarded(fun() -> {reply, do_prune(User, Revoked), State} end);
handle_call({forget, User, Room}, _From, State) ->
    guarded(fun() -> {reply, do_forget(User, Room), State} end);
handle_call(_Request, _From, State) ->
    {reply, {error, unavailable}, State}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast({release, User, Pid}, State) ->
    guarded(fun() -> {noreply, do_release(User, Pid, State)} end);
handle_cast({cancel, User, Pid}, State) ->
    guarded(fun() -> {noreply, do_cancel(User, Pid, State)} end);
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({'DOWN', MRef, process, _Pid, _Reason}, #{monitors := Monitors} = State) ->
    guarded(fun() ->
        case maps:find(MRef, Monitors) of
            {ok, User} ->
                {noreply, pass_lock(User, State#{monitors := maps:remove(MRef, Monitors)})};
            error ->
                {noreply, State}
        end
    end);
handle_info(_Info, State) ->
    {noreply, State}.

%% Counts only: the real state, the last message and the exit reason hold user-to-room links
%% and would otherwise be printed in a crash report.
-spec format_status(map()) -> map().
format_status(Status) ->
    Counts =
        case Status of
            #{state := #{locks := Locks}} -> maps:size(Locks);
            _ -> 0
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
    Redacted#{state => #{rows => rows(), locks => Counts}}.

%%% Internals ------------------------------------------------------------------------------

%% Any unexpected failure becomes a bare atom: an exit reason carrying the arguments or the
%% stack would embed a user JID and a room (never logged, see the module comment).
-spec guarded(fun(() -> Result)) -> Result when Result :: term().
guarded(Fun) ->
    try
        Fun()
    catch
        _:_ -> exit(membership_failed)
    end.

-spec rows() -> non_neg_integer().
rows() ->
    case ets:info(?TABLE, size) of
        N when is_integer(N) -> N;
        _ -> 0
    end.

-spec lookup(binary()) -> entry() | none.
lookup(User) ->
    case ets:lookup(?TABLE, User) of
        [{User, Current, Pending, ActiveMs}] ->
            #{current => Current, pending => Pending, active_ms => ActiveMs};
        [] ->
            none
    end.

-spec insert(binary(), entry()) -> true.
insert(User, #{current := Current, pending := Pending, active_ms := ActiveMs}) ->
    ets:insert(?TABLE, {User, Current, Pending, ActiveMs}).

-spec now_ms() -> integer().
now_ms() ->
    erlang:monotonic_time(millisecond).

%% A call to this process; Allowed are the answers passed on, anything else (or a dead
%% process) is `unavailable`.
-spec call(term(), [term()]) -> term().
call(Request, Allowed) ->
    try gen_server:call(?MODULE, Request) of
        Reply ->
            case lists:member(Reply, Allowed) of
                true -> Reply;
                false -> {error, unavailable}
            end
    catch
        exit:_ -> {error, unavailable}
    end.

-spec do_refresh(binary(), binary()) -> ok | {error, changed}.
do_refresh(User, Room) ->
    case lookup(User) of
        #{current := Room} = Entry ->
            true = insert(User, Entry#{active_ms := now_ms()}),
            ok;
        _ ->
            {error, changed}
    end.

-spec do_prune(binary(), [binary()]) -> ok.
do_prune(User, Revoked) ->
    case lookup(User) of
        #{pending := Pending} = Entry ->
            true = insert(User, Entry#{pending := Pending -- Revoked}),
            ok;
        none ->
            ok
    end.

-spec do_forget(binary(), binary()) -> ok | {error, changed}.
do_forget(User, Room) ->
    case lookup(User) of
        #{current := Room, pending := []} ->
            true = ets:delete(?TABLE, User),
            ok;
        _ ->
            {error, changed}
    end.

-spec do_adopt(binary(), binary()) -> ok | {error, exists}.
do_adopt(User, Room) ->
    case ets:insert_new(?TABLE, {User, Room, [], now_ms()}) of
        true -> ok;
        false -> {error, exists}
    end.

-spec do_requeue(binary(), [binary()]) -> ok | {error, unavailable}.
do_requeue(User, Rooms) ->
    case lookup(User) of
        none ->
            {error, unavailable};
        Entry ->
            {New, Dropped} = requeue_entry(Entry, Rooms, ?MAX_PENDING),
            true = insert(User, New),
            case Dropped of
                0 -> ok;
                _ -> logger:warning(#{event => membership_pending_dropped, count => Dropped})
            end,
            ok
    end.

-spec do_acquire(binary(), pid(), gen_server:from(), state()) ->
    {reply, ok | {error, busy}, state()} | {noreply, state()}.
do_acquire(User, Pid, From, #{locks := Locks, monitors := Monitors} = State) ->
    case maps:find(User, Locks) of
        error ->
            MRef = erlang:monitor(process, Pid),
            Lock = {Pid, MRef, queue:new()},
            {reply, ok, State#{
                locks := Locks#{User => Lock}, monitors := Monitors#{MRef => User}
            }};
        {ok, {Holder, MRef, Queue}} ->
            case queue:len(Queue) >= ?MAX_WAITERS of
                true ->
                    {reply, {error, busy}, State};
                false ->
                    Lock = {Holder, MRef, queue:in({From, Pid}, Queue)},
                    {noreply, State#{locks := Locks#{User => Lock}}}
            end
    end.

-spec do_release(binary(), pid(), state()) -> state().
do_release(User, Pid, #{locks := Locks, monitors := Monitors} = State) ->
    case maps:find(User, Locks) of
        {ok, {Pid, MRef, _Queue}} ->
            erlang:demonitor(MRef, [flush]),
            pass_lock(User, State#{monitors := maps:remove(MRef, Monitors)});
        _ ->
            State
    end.

%% A waiter that gave up leaves the queue; if it was granted the lock in the meantime it
%% releases it.
-spec do_cancel(binary(), pid(), state()) -> state().
do_cancel(User, Pid, #{locks := Locks} = State) ->
    case maps:find(User, Locks) of
        {ok, {Pid, _MRef, _Queue}} ->
            do_release(User, Pid, State);
        {ok, {Holder, MRef, Queue}} ->
            Kept = queue:filter(fun({_From, P}) -> P =/= Pid end, Queue),
            State#{locks := Locks#{User => {Holder, MRef, Kept}}};
        error ->
            State
    end.

%% The lock of User is free (its monitor is already gone): hand it to the next waiter or drop it.
-spec pass_lock(binary(), state()) -> state().
pass_lock(User, #{locks := Locks, monitors := Monitors} = State) ->
    {_Holder, _OldRef, Queue} = maps:get(User, Locks),
    case queue:out(Queue) of
        {empty, _} ->
            State#{locks := maps:remove(User, Locks)};
        {{value, {From, Pid}}, Rest} ->
            MRef = erlang:monitor(process, Pid),
            gen_server:reply(From, ok),
            State#{
                locks := Locks#{User => {Pid, MRef, Rest}},
                monitors := Monitors#{MRef => User}
            }
    end.
