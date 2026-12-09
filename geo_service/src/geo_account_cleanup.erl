%% Delayed removal of sign-up orphan accounts (slice 4c-2, ADR-027 U3-A).
%%
%% When registerUser fails with a timeout or a bad answer, the account may still be created by a
%% slow MongooseIM after geo_session's immediate rollback removeUser ran (and found nothing). Such
%% an account has no profile and a password nobody knows. geo_session hands its localpart to
%% schedule/1 when the immediate removal did not remove anything; this process then retries
%% removeUser after each delay in `delays_ms` (intervals, default 30 s and then 90 s more). It stops
%% at the first `ok` (removed). `not_found` on the last attempt means the registration never
%% committed (`absent`). Any other answer on the last attempt is `failed`.
%%
%% Only localparts geo_service generated itself ever reach this process (u + 32 lowercase hex), and
%% only from the rollback of a registration whose profile was deleted, so the account can never be
%% somebody else's. Pending attempts live in timers and are lost on a restart (accepted: the account
%% is harmless, it holds no profile and no memberships).
%%
%% Privacy: the localpart is never logged and never in the state; events carry atoms and integers
%% only, format_status/1 reduces the state to counts and redacts messages, and every callback turns
%% an unexpected failure into a bare atom exit.
-module(geo_account_cleanup).
-behaviour(gen_server).

-export([start_link/1, schedule/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).
-export_type([cfg/0]).

-define(MAX_PENDING, 1000).

-type cfg() :: #{
    admin := geo_xmpp_admin:admin(),
    xmpp_domain := binary(),
    delays_ms := [pos_integer(), ...]
}.
-type state() :: #{cfg := cfg(), pending := non_neg_integer()}.

-spec start_link(cfg()) -> gen_server:start_ret().
start_link(Cfg) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Cfg, []).

%% Fire and forget; a no-op when the process is not running or the argument is not a localpart
%% this service could have generated.
-spec schedule(Localpart :: binary()) -> ok.
schedule(Localpart) ->
    case is_localpart(Localpart) of
        true -> gen_server:cast(?MODULE, {schedule, Localpart});
        false -> ok
    end.

-spec init(cfg()) -> {ok, state()}.
init(Cfg) ->
    {ok, #{cfg => Cfg, pending => 0}}.

-spec handle_call(term(), gen_server:from(), state()) -> {reply, {error, unavailable}, state()}.
handle_call(_Request, _From, State) ->
    {reply, {error, unavailable}, State}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast({schedule, _Localpart}, #{pending := Pending} = State) when Pending >= ?MAX_PENDING ->
    guarded(fun() ->
        logger:warning(#{event => account_cleanup_dropped, pending => Pending}),
        {noreply, State}
    end);
handle_cast({schedule, Localpart}, #{cfg := #{delays_ms := [First | Rest]}} = State) ->
    guarded(fun() ->
        case is_localpart(Localpart) of
            true ->
                _ = erlang:send_after(First, self(), {attempt, Localpart, Rest}),
                {noreply, bump(1, State)};
            false ->
                {noreply, State}
        end
    end);
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({attempt, Localpart, Rest}, #{cfg := #{admin := Admin, xmpp_domain := Domain}} = State) ->
    guarded(fun() ->
        Result = geo_xmpp_admin:remove_user(Admin, Domain, Localpart),
        case {outcome(Result, Rest), Rest} of
            {retry, [Next | Later]} ->
                _ = erlang:send_after(Next, self(), {attempt, Localpart, Later}),
                {noreply, State};
            {Done, _} ->
                logger:notice(#{event => account_cleanup, result => Done}),
                {noreply, bump(-1, State)}
        end
    end);
handle_info(_Info, State) ->
    {noreply, State}.

-spec format_status(map()) -> map().
format_status(Status) ->
    Redacted = maps:map(
        fun
            (message, _) -> redacted;
            (reason, _) -> redacted;
            (log, _) -> [];
            (state, #{pending := P}) -> #{pending => P};
            (state, _) -> redacted;
            (_, V) -> V
        end,
        Status
    ),
    Redacted.

%%% Internals ---------------------------------------------------------------------------------

%% removed: the orphan is gone. Otherwise retry while attempts remain; on the last one, not_found
%% means the late registration never committed.
-spec outcome(ok | {error, atom()}, [pos_integer()]) -> retry | removed | absent | failed.
outcome(ok, _Rest) -> removed;
outcome(_, [_ | _]) -> retry;
outcome({error, not_found}, []) -> absent;
outcome(_, []) -> failed.

-spec bump(integer(), state()) -> state().
bump(N, #{pending := P} = State) -> State#{pending := max(0, P + N)}.

-spec is_localpart(term()) -> boolean().
is_localpart(<<"u", Hex:32/binary>>) ->
    lists:all(
        fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
        binary_to_list(Hex)
    );
is_localpart(_) ->
    false.

%% Any unexpected failure becomes a bare atom: an exit reason carrying arguments or the stack
%% could embed a localpart.
-spec guarded(fun(() -> Result)) -> Result when Result :: term().
guarded(Fun) ->
    try
        Fun()
    catch
        _:_ -> exit(account_cleanup_failed)
    end.
