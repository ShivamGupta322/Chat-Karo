%% Delayed removal of sign-up orphan accounts (slice 4c-2, ADR-027 U3-A).
-module(geo_account_cleanup_tests).

-include_lib("eunit/include/eunit.hrl").

-define(LP, <<"u0123456789abcdef0123456789abcdef">>).
-define(LOG, geo_account_cleanup_tests_log).

-export([log/2]).

cleanup_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        {timeout, 30, fun removed_on_the_first_attempt/0},
        {timeout, 30, fun not_found_then_removed/0},
        {timeout, 30, fun absent_when_never_registered/0},
        {timeout, 30, fun failed_when_mim_stays_down/0},
        {timeout, 30, fun not_a_generated_localpart_is_ignored/0},
        {timeout, 30, fun schedule_without_the_process_is_a_noop/0},
        {timeout, 30, fun pending_is_capped/0},
        {timeout, 30, fun status_and_events_hold_no_localpart/0},
        {timeout, 30, fun crash_exits_with_a_bare_atom/0}
    ]}.

setup() ->
    ok = meck:new(geo_xmpp_admin, [no_link]),
    ?LOG = ets:new(?LOG, [named_table, public, ordered_set]),
    ok = logger:add_handler(?MODULE, ?MODULE, #{level => all}),
    ok.

teardown(_) ->
    _ = logger:remove_handler(?MODULE),
    stop(),
    ets:delete(?LOG),
    meck:unload(geo_xmpp_admin).

log(#{msg := {report, R}}, _) ->
    true = ets:insert(?LOG, {erlang:unique_integer([monotonic]), R}),
    ok;
log(_, _) ->
    ok.

start(Delays) ->
    {ok, Pid} = geo_account_cleanup:start_link(#{
        admin => #{url => "http://127.0.0.1:1/api/graphql", authorization => <<"Basic x">>},
        xmpp_domain => <<"chaterl.localhost">>,
        delays_ms => Delays
    }),
    unlink(Pid),
    Pid.

stop() ->
    case whereis(geo_account_cleanup) of
        undefined ->
            ok;
        Pid ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, _, _, _} -> ok
            end
    end.

%% Answers in order, the last one repeated.
answers(List) ->
    Seq = ets:new(seq, [public]),
    true = ets:insert(Seq, {n, 0}),
    meck:expect(geo_xmpp_admin, remove_user, fun(_, <<"chaterl.localhost">>, ?LP) ->
        N = ets:update_counter(Seq, n, 1),
        lists:nth(min(N, length(List)), List)
    end).

calls() -> meck:num_calls(geo_xmpp_admin, remove_user, '_').

results() -> [Res || {_, #{event := account_cleanup, result := Res}} <- ets:tab2list(?LOG)].

wait_result() -> wait_result(3000).
wait_result(T) when T =< 0 -> results();
wait_result(T) ->
    case results() of
        [] ->
            timer:sleep(20),
            wait_result(T - 20);
        R ->
            R
    end.

pending() ->
    {status, _, _, Items} = sys:get_status(geo_account_cleanup),
    Data = lists:flatten([D || L <- Items, is_list(L), {data, D} <- L]),
    proplists:get_value("State", Data).

removed_on_the_first_attempt() ->
    answers([ok]),
    _ = start([50, 50]),
    ok = geo_account_cleanup:schedule(?LP),
    ?assertEqual(#{pending => 1}, pending()),
    ?assertEqual([removed], wait_result()),
    ?assertEqual(1, calls()),
    ?assertEqual(#{pending => 0}, pending()).

not_found_then_removed() ->
    answers([{error, not_found}, ok]),
    _ = start([50, 50]),
    ok = geo_account_cleanup:schedule(?LP),
    ?assertEqual([removed], wait_result()),
    ?assertEqual(2, calls()).

absent_when_never_registered() ->
    answers([{error, not_found}]),
    _ = start([50, 50, 50]),
    ok = geo_account_cleanup:schedule(?LP),
    ?assertEqual([absent], wait_result()),
    ?assertEqual(3, calls()).

failed_when_mim_stays_down() ->
    answers([{error, not_found}, {error, unavailable}]),
    _ = start([50, 50]),
    ok = geo_account_cleanup:schedule(?LP),
    ?assertEqual([failed], wait_result()),
    ?assertEqual(2, calls()).

not_a_generated_localpart_is_ignored() ->
    answers([ok]),
    _ = start([20]),
    [
        ok = geo_account_cleanup:schedule(X)
     || X <- [<<"alice">>, <<"u0123">>, <<"U0123456789ABCDEF0123456789ABCDEF">>, 42]
    ],
    %% a cast sent past schedule/1's own check is refused by the process too
    gen_server:cast(geo_account_cleanup, {schedule, <<"nearby-rooms">>}),
    timer:sleep(150),
    ?assertEqual(0, calls()),
    ?assertEqual(#{pending => 0}, pending()).

schedule_without_the_process_is_a_noop() ->
    undefined = whereis(geo_account_cleanup),
    ?assertEqual(ok, geo_account_cleanup:schedule(?LP)).

pending_is_capped() ->
    answers([ok]),
    _ = start([600000]),
    [ok = geo_account_cleanup:schedule(?LP) || _ <- lists:seq(1, 1001)],
    ?assertEqual(#{pending => 1000}, pending()),
    ?assertMatch(
        [#{event := account_cleanup_dropped, pending := 1000}],
        [R || {_, #{event := account_cleanup_dropped} = R} <- ets:tab2list(?LOG)]
    ),
    ?assertEqual(0, calls()).

status_and_events_hold_no_localpart() ->
    answers([{error, not_found}, ok]),
    Pid = start([50, 50]),
    ok = geo_account_cleanup:schedule(?LP),
    Status = lists:flatten(io_lib:format("~p", [sys:get_status(Pid)])),
    ?assertEqual(nomatch, string:find(Status, binary_to_list(?LP))),
    ?assertEqual([removed], wait_result()),
    Events = lists:flatten(io_lib:format("~p", [ets:tab2list(?LOG)])),
    ?assertEqual(nomatch, string:find(Events, "u0123456789abcdef")).

crash_exits_with_a_bare_atom() ->
    meck:expect(geo_xmpp_admin, remove_user, fun(_, _, _) -> error({boom, ?LP}) end),
    Pid = start([20]),
    Ref = monitor(process, Pid),
    ok = geo_account_cleanup:schedule(?LP),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(account_cleanup_failed, Reason)
    after 3000 -> error(no_exit)
    end.
