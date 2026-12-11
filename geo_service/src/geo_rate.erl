%% Rate limits and the impossible-jump check (ADR-026). One public ETS table, owned by this
%% supervised gen_server and written by the request processes with atomic ets operations: a
%% request never calls this process, so a slow or dead owner can't slow a request down, and
%% no check can wait on a lock. The owner creates the table, keeps the per-boot key, sweeps
%% expired rows and logs a summary. This is the only module that writes the table.
%%
%% Token buckets are one integer per key (GCRA: the theoretical arrival time, in monotonic
%% milliseconds), taken with a single ets:update_counter/4. Monotonic time is NEGATIVE on this
%% VM, so 0 never means "empty": the default object of update_counter is {Key, Now}.
%%
%% Fail open: every public function is total. A missing table (this process restarting), a missing
%% config row or an unexpected argument means "allowed". The table is lost on a restart (an empty
%% table is a full bucket and no previous cell). When the table holds max_rows rows, a key that
%% is not in it yet is allowed and not tracked.
%%
%% Privacy: keys are HMAC-SHA256 (truncated to 16 bytes) of a tagged JID or client-IP bucket key
%% under a random key created at start and kept only in the table (P1-A); a row holds no raw IP
%% or JID. The only place data about a user sits is {move, Key} = the user's last accepted cell
%% and the time, swept after reset_after_ms (+ one sweep). The request path never logs. This
%% process logs integers and atoms only (never a key, IP, user, cell or room), and
%% format_status/1 and the guarded callbacks make sure no crash report or sys:get_status carries
%% table contents.
-module(geo_rate).
-behaviour(gen_server).

-export([start_link/1]).
-export([take_user/2, take_ip/3, check_move/2, accept_move/2]).
-export([gcra/3, pseudonym/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).
-export_type([cfg/0, kind/0, bucket/0]).

-define(TABLE, geo_rate).
-define(CFG, '$cfg').
-define(STAT_KINDS, [locate, places, report, session, renew, jump]).

-type kind() :: locate | places | report | session | renew.
-type bucket() :: #{capacity := pos_integer(), interval_ms := pos_integer()}.
-type cfg() :: #{
    buckets := #{kind() => bucket()},
    max_speed_mps := pos_integer(),
    reset_after_ms := pos_integer(),
    sweep_interval_ms := pos_integer(),
    max_rows := pos_integer(),
    trusted_proxies := [geo_client_ip:cidr()]
}.
-type state() :: #{sweep_ms := pos_integer(), timer := reference()}.

%%% API (request processes) ----------------------------------------------------------------

-spec start_link(cfg()) -> gen_server:start_ret().
start_link(Cfg) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Cfg, []).

%% Take a token from the user's bucket. {limited, S}: retry after S seconds.
-spec take_user(locate | places | report, UserJid :: binary()) ->
    ok | {limited, RetryAfterS :: pos_integer()}.
take_user(Kind, UserJid) ->
    open(fun() ->
        Cfg = cfg(),
        take(Kind, <<"u:", UserJid/binary>>, Cfg)
    end).

%% Take a token from the bucket of the client IP behind Peer (cowboy_req:peer/1) and the raw
%% X-Forwarded-For header value.
-spec take_ip(session | renew, Peer :: term(), Xff :: binary() | undefined) ->
    ok | {limited, RetryAfterS :: pos_integer()}.
take_ip(Kind, Peer, Xff) ->
    open(fun() ->
        #{trusted_proxies := Trusted} = Cfg = cfg(),
        Key = geo_client_ip:bucket_key(geo_client_ip:resolve(Peer, Xff, Trusted)),
        take(Kind, <<"ip:", Key/binary>>, Cfg)
    end).

%% Is the move from the user's last accepted cell to Geohash plausible? Read only.
-spec check_move(UserJid :: binary(), geohash:geohash()) ->
    ok | {error, {implausible_move, RetryAfterS :: pos_integer()}}.
check_move(UserJid, Geohash) ->
    open_move(fun() ->
        #{hmac_key := Hk, max_speed_mps := Speed, reset_after_ms := Reset} = cfg(),
        Key = {move, pseudonym(Hk, <<"u:", UserJid/binary>>)},
        Prev =
            case ets:lookup(?TABLE, Key) of
                [{Key, Cell, AcceptedMs}] -> {Cell, AcceptedMs};
                _ -> none
            end,
        Params = #{max_speed_mps => Speed, reset_after_ms => Reset},
        case geo_move:verdict(Prev, Geohash, erlang:monotonic_time(millisecond), Params) of
            ok ->
                ok;
            {reject, WaitMs} ->
                bump(jump),
                {error, {implausible_move, ceil_s(WaitMs)}}
        end
    end).

%% Record Geohash as the user's last accepted cell, now. Called after a successful grant only.
-spec accept_move(UserJid :: binary(), geohash:geohash()) -> ok.
accept_move(UserJid, Geohash) ->
    try
        #{hmac_key := Hk, max_rows := Max} = cfg(),
        Key = {move, pseudonym(Hk, <<"u:", UserJid/binary>>)},
        case room_for(Key, Max) of
            true -> true = ets:insert(?TABLE, {Key, Geohash, erlang:monotonic_time(millisecond)});
            false -> true
        end,
        ok
    catch
        _:_ -> ok
    end.

%%% Pure ------------------------------------------------------------------------------------

%% The token bucket as arithmetic, mirroring the single update_counter of take/3. Tat is the
%% stored theoretical arrival time (any value =< Now is an empty row). On allow the new Tat is
%% returned; on deny nothing is consumed and WaitMs is the time until a token is available.
-spec gcra(Tat :: integer(), NowMs :: integer(), bucket()) ->
    {allow, NewTat :: integer()} | {deny, WaitMs :: pos_integer()}.
gcra(Tat, Now, #{capacity := Capacity, interval_ms := Interval}) ->
    NewTat = max(Tat, Now) + Interval,
    case NewTat - Now =< Capacity * Interval of
        true -> {allow, NewTat};
        false -> {deny, NewTat - Now - Capacity * Interval}
    end.

-spec pseudonym(HmacKey :: binary(), Tagged :: binary()) -> binary().
pseudonym(HmacKey, Tagged) ->
    crypto:macN(hmac, sha256, HmacKey, Tagged, 16).

%%% Internals (request processes) -------------------------------------------------------------

-spec open(fun(() -> ok | {limited, pos_integer()})) -> ok | {limited, pos_integer()}.
open(Fun) ->
    try
        Fun()
    catch
        _:_ -> ok
    end.

-spec open_move(fun(() -> ok | {error, {implausible_move, pos_integer()}})) ->
    ok | {error, {implausible_move, pos_integer()}}.
open_move(Fun) ->
    try
        Fun()
    catch
        _:_ -> ok
    end.

-spec cfg() -> map().
cfg() ->
    [{?CFG, Cfg}] = ets:lookup(?TABLE, ?CFG),
    Cfg.

-spec take(kind(), binary(), map()) -> ok | {limited, pos_integer()}.
take(Kind, Tagged, #{hmac_key := Hk, buckets := Buckets, max_rows := Max}) ->
    Key = {bucket, Kind, pseudonym(Hk, Tagged)},
    case room_for(Key, Max) of
        false ->
            ok;
        true ->
            #{capacity := Capacity, interval_ms := Interval} = maps:get(Kind, Buckets),
            Now = erlang:monotonic_time(millisecond),
            %% Tat := max(Tat, Now) + Interval, in one atomic step (see gcra/3).
            [_, Tat] = ets:update_counter(
                ?TABLE, Key, [{2, -1, Now, Now - 1}, {2, Interval + 1}], {Key, Now}
            ),
            case Tat - Now =< Capacity * Interval of
                true ->
                    ok;
                false ->
                    %% Undo: nothing was consumed. No clamp can have interleaved because
                    %% Tat > Now + Capacity * Interval. (Exact unless this process was descheduled
                    %% for more than Capacity * Interval between reading the clock and the
                    %% update; then a concurrent request may get one free token. Harmless.)
                    _ = ets:update_counter(?TABLE, Key, {2, -Interval}, {Key, Now}),
                    bump(Kind),
                    {limited, ceil_s(Tat - Now - Capacity * Interval)}
            end
    end.

%% A row that exists is always updatable; a new key needs room.
-spec room_for(term(), pos_integer()) -> boolean().
room_for(Key, Max) ->
    ets:member(?TABLE, Key) orelse ets:info(?TABLE, size) < Max.

-spec bump(kind() | jump) -> ok.
bump(Stat) ->
    _ = ets:update_counter(?TABLE, {stat, Stat}, 1, {{stat, Stat}, 0}),
    ok.

-spec ceil_s(pos_integer()) -> pos_integer().
ceil_s(Ms) -> max(1, (Ms + 999) div 1000).

%%% gen_server -----------------------------------------------------------------------------

-spec init(cfg()) -> {ok, state()}.
init(#{sweep_interval_ms := SweepMs} = Cfg) ->
    ?TABLE = ets:new(?TABLE, [public, named_table, set, {write_concurrency, true}]),
    true = ets:insert(?TABLE, {?CFG, Cfg#{hmac_key => crypto:strong_rand_bytes(32)}}),
    true = ets:insert(?TABLE, [{{stat, Kind}, 0} || Kind <- ?STAT_KINDS]),
    {ok, #{sweep_ms => SweepMs, timer => arm(SweepMs)}}.

-spec handle_call(term(), gen_server:from(), state()) -> {reply, {error, unknown}, state()}.
handle_call(_Request, _From, State) ->
    {reply, {error, unknown}, State}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info(sweep, #{sweep_ms := SweepMs, timer := Timer} = State) ->
    guarded(fun() ->
        _ = erlang:cancel_timer(Timer),
        sweep(),
        {noreply, State#{timer := arm(SweepMs)}}
    end);
handle_info(_Info, State) ->
    {noreply, State}.

%% Counts only: the state, the last message and the exit reason are reduced so that nothing
%% from the table can appear in sys:get_status/1 or a crash report.
-spec format_status(map()) -> map().
format_status(Status) ->
    Redacted = maps:map(
        fun
            (message, _) -> redacted;
            (reason, _) -> redacted;
            (log, _) -> [];
            (_, V) -> V
        end,
        Status
    ),
    Redacted#{state => #{rows => rows()}}.

%%% Internals (owner) ------------------------------------------------------------------------

-spec arm(pos_integer()) -> reference().
arm(Ms) ->
    erlang:send_after(Ms, self(), sweep).

%% Any unexpected failure becomes a bare atom: an exit reason carrying arguments or the stack
%% could embed table contents.
-spec guarded(fun(() -> Result)) -> Result when Result :: term().
guarded(Fun) ->
    try
        Fun()
    catch
        _:_ -> exit(rate_failed)
    end.

-spec rows() -> non_neg_integer().
rows() ->
    case ets:info(?TABLE, size) of
        N when is_integer(N) -> N;
        _ -> 0
    end.

%% Buckets at rest (Tat =< Now) are full buckets, which is the same as no row. Last cells older
%% than the reset can no longer fail a check.
-spec sweep() -> ok.
sweep() ->
    Now = erlang:monotonic_time(millisecond),
    #{reset_after_ms := Reset, max_rows := Max} = cfg(),
    _ = ets:select_delete(?TABLE, [{{{bucket, '_', '_'}, '$1'}, [{'=<', '$1', Now}], [true]}]),
    _ = ets:select_delete(
        ?TABLE, [{{{move, '_'}, '_', '$1'}, [{'<', '$1', Now - Reset}], [true]}]
    ),
    Counts = [{Kind, drain(Kind)} || Kind <- ?STAT_KINDS],
    Rows = rows(),
    case lists:any(fun({_, N}) -> N > 0 end, Counts) of
        true -> logger:notice(maps:from_list([{event, rate_summary}, {rows, Rows} | Counts]));
        false -> ok
    end,
    case Rows >= Max of
        true -> logger:warning(#{event => rate_table_full, rows => Rows});
        false -> ok
    end,
    ok.

%% Read, then subtract what was read: increments that arrive in between are kept.
-spec drain(kind() | jump) -> non_neg_integer().
drain(Stat) ->
    case ets:lookup(?TABLE, {stat, Stat}) of
        [{_, N}] when N > 0 ->
            _ = ets:update_counter(?TABLE, {stat, Stat}, -N),
            N;
        _ ->
            0
    end.
