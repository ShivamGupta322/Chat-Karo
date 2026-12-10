-module(geo_room_janitor_tests).

-include_lib("eunit/include/eunit.hrl").

%% logger handler callback
-export([log/2]).

-define(HANDLER, geo_room_janitor_test_capture).
-define(TABLE, geo_room_janitor_test_log).
-define(ID, <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>).
-define(ID2, <<"r_onaamr6ecnpwtuts625b2ua4c7">>).
-define(MUC, <<"muc.chaterl.localhost">>).

%%% Pure ---------------------------------------------------------------------------------------

cutoff_test_() ->
    [
        ?_assertEqual(
            {1765, 296000, 0}, geo_room_janitor:cutoff(1765296000000000 + 86400000000, 86400000)
        ),
        ?_assertEqual({0, 1, 500}, geo_room_janitor:cutoff(1000500, 0)),
        ?_assertEqual({0, 0, 0}, geo_room_janitor:cutoff(10, 1))
    ].

verdict_test_() ->
    V = fun(Step, Result) -> geo_room_janitor:verdict(Step, Result, room(?ID)) end,
    [
        ?_assertEqual({next, claim}, V(occupants, {ok, []})),
        ?_assertEqual({done, occupied}, V(occupants, {ok, [<<"u@d">>]})),
        ?_assertEqual({done, failed}, V(occupants, {error, unavailable})),
        ?_assertEqual({next, delete}, V(claim, ok)),
        ?_assertEqual({done, touched}, V(claim, not_idle)),
        ?_assertEqual({done, failed}, V(claim, {error, mongo_unavailable})),
        ?_assertEqual({done, retired}, V(delete, ok)),
        ?_assertEqual({done, failed}, V(delete, {error, failed}))
    ].

%%% Process ------------------------------------------------------------------------------------

janitor_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        fun retires_an_idle_empty_room/0,
        fun occupied_room_is_touched_and_kept/0,
        fun touched_room_is_not_deleted/0,
        fun failed_delete_restores_the_document/0,
        fun occupants_failure_never_claims/0,
        fun mongo_down_defers/0,
        fun empty_pass_logs_nothing/0,
        fun several_rooms_counted/0,
        fun cutoff_uses_the_idle_window/0,
        fun tick_runs_a_pass/0,
        fun status_holds_no_room/0,
        fun crash_exits_with_a_bare_atom/0
    ]}.

setup() ->
    ok = meck:new(geo_store, []),
    ok = meck:new(geo_room_access, []),
    ok = meck:expect(geo_store, touch_room, fun(_, _) -> {ok, updated} end),
    ok = meck:expect(geo_store, restore_room, fun(_) -> ok end),
    ok = meck:expect(geo_store, delete_room_if_idle, fun(_, _) -> ok end),
    ok = meck:expect(geo_room_access, occupants, fun(_, _) -> {ok, []} end),
    ok = meck:expect(geo_room_access, delete_room, fun(_, _) -> ok end),
    ?TABLE = ets:new(?TABLE, [named_table, public, bag]),
    ok = logger:add_handler(?HANDLER, ?MODULE, #{level => all}),
    ok.

teardown(_) ->
    case whereis(geo_room_janitor) of
        undefined ->
            ok;
        Pid ->
            unlink(Pid),
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, _, _, _} -> ok
            end
    end,
    _ = logger:remove_handler(?HANDLER),
    ets:delete(?TABLE),
    meck:unload(),
    ok.

log(#{msg := {report, #{event := Event} = Report}}, _Config) when
    Event =:= room_janitor_done; Event =:= room_janitor_deferred
->
    ets:insert(?TABLE, {Event, Report}),
    ok;
log(_Event, _Config) ->
    ok.

retires_an_idle_empty_room() ->
    idle([room(?ID)]),
    start(3600000),
    ?assertEqual({ok, #{retired => 1}}, geo_room_janitor:run_now(1000)),
    Jid = <<?ID/binary, "@", ?MUC/binary>>,
    ?assertMatch(
        [{_, {geo_room_access, occupants, [#{muc_domain := ?MUC}, Jid]}, _}], hist(occupants)
    ),
    ?assertMatch(
        [{_, {geo_store, delete_room_if_idle, [?ID, {_, _, _}]}, _}], hist(delete_room_if_idle)
    ),
    ?assertMatch([{_, {geo_room_access, delete_room, [_, Jid]}, _}], hist(delete_room)),
    ?assertEqual(0, meck:num_calls(geo_store, restore_room, '_')),
    ?assertEqual(
        [#{event => room_janitor_done, retired => 1}], logged(room_janitor_done)
    ).

occupied_room_is_touched_and_kept() ->
    idle([room(?ID)]),
    meck:expect(geo_room_access, occupants, fun(_, _) -> {ok, [<<"u1@chaterl.localhost">>]} end),
    start(3600000),
    ?assertEqual({ok, #{occupied => 1}}, geo_room_janitor:run_now(1000)),
    ?assertEqual(1, meck:num_calls(geo_store, touch_room, [?ID, 7])),
    ?assertEqual(0, meck:num_calls(geo_store, delete_room_if_idle, '_')),
    ?assertEqual(0, meck:num_calls(geo_room_access, delete_room, '_')).

touched_room_is_not_deleted() ->
    idle([room(?ID)]),
    meck:expect(geo_store, delete_room_if_idle, fun(_, _) -> not_idle end),
    start(3600000),
    ?assertEqual({ok, #{touched => 1}}, geo_room_janitor:run_now(1000)),
    ?assertEqual(0, meck:num_calls(geo_room_access, delete_room, '_')).

failed_delete_restores_the_document() ->
    idle([room(?ID)]),
    meck:expect(geo_room_access, delete_room, fun(_, _) -> {error, unavailable} end),
    start(3600000),
    ?assertEqual({ok, #{failed => 1}}, geo_room_janitor:run_now(1000)),
    ?assertEqual(1, meck:num_calls(geo_store, restore_room, [room(?ID)])).

occupants_failure_never_claims() ->
    idle([room(?ID)]),
    meck:expect(geo_room_access, occupants, fun(_, _) -> {error, failed} end),
    start(3600000),
    ?assertEqual({ok, #{failed => 1}}, geo_room_janitor:run_now(1000)),
    ?assertEqual(0, meck:num_calls(geo_store, delete_room_if_idle, '_')),
    ?assertEqual(0, meck:num_calls(geo_store, restore_room, '_')).

mongo_down_defers() ->
    meck:expect(geo_store, idle_rooms, fun(_, _) -> {error, mongo_unavailable} end),
    start(3600000),
    ?assertEqual({error, unavailable}, geo_room_janitor:run_now(1000)),
    ?assertEqual(
        [#{event => room_janitor_deferred, reason => mongo_unavailable}],
        logged(room_janitor_deferred)
    ),
    %% Still serving.
    idle([]),
    ?assertEqual({ok, #{}}, geo_room_janitor:run_now(1000)).

empty_pass_logs_nothing() ->
    idle([]),
    start(3600000),
    ?assertEqual({ok, #{}}, geo_room_janitor:run_now(1000)),
    ?assertEqual([], logged(room_janitor_done)).

several_rooms_counted() ->
    idle([room(?ID), room(?ID2)]),
    meck:expect(geo_store, delete_room_if_idle, fun
        (?ID, _) -> ok;
        (?ID2, _) -> not_idle
    end),
    start(3600000),
    ?assertEqual({ok, #{retired => 1, touched => 1}}, geo_room_janitor:run_now(1000)),
    ?assertEqual(50, meck:capture(first, geo_store, idle_rooms, '_', 2)).

cutoff_uses_the_idle_window() ->
    idle([]),
    start(3600000),
    Before = os:system_time(microsecond),
    {ok, _} = geo_room_janitor:run_now(3600000),
    After = os:system_time(microsecond),
    {Mega, S, Us} = meck:capture(first, geo_store, idle_rooms, '_', 1),
    Cutoff = (Mega * 1000000 + S) * 1000000 + Us,
    ?assert(Cutoff >= Before - 3600000000),
    ?assert(Cutoff =< After - 3600000000).

tick_runs_a_pass() ->
    idle([room(?ID)]),
    start(50),
    ok = wait_until(fun() -> meck:num_calls(geo_room_access, delete_room, '_') >= 1 end, 3000),
    ?assertEqual(86400000, idle_window_ms()).

status_holds_no_room() ->
    meck:expect(geo_room_access, occupants, fun(_, _) ->
        timer:sleep(300),
        {ok, []}
    end),
    idle([room(?ID)]),
    Pid = start(3600000),
    Self = self(),
    spawn(fun() -> Self ! {done, geo_room_janitor:run_now(1000)} end),
    timer:sleep(100),
    Status = sys:get_status(Pid),
    Printed = lists:flatten(io_lib:format("~0p", [Status])),
    ?assertEqual(nomatch, string:find(Printed, "r_nbb4")),
    ?assertEqual(nomatch, string:find(Printed, "admin-secret")),
    receive
        {done, {ok, #{retired := 1}}} -> ok
    after 5000 -> ?assert(false)
    end.

crash_exits_with_a_bare_atom() ->
    meck:expect(geo_store, idle_rooms, fun(_, _) -> error({boom, ?ID}) end),
    Pid = start(3600000),
    unlink(Pid),
    Ref = monitor(process, Pid),
    _ = geo_room_janitor:run_now(1000),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(room_janitor_failed, Reason)
    after 5000 -> ?assert(false)
    end.

%%% Helpers ------------------------------------------------------------------------------------

start(Interval) ->
    {ok, Pid} = geo_room_janitor:start_link(cfg(Interval)),
    Pid.

cfg(Interval) ->
    #{
        admin => #{
            url => "http://127.0.0.1:1/api/graphql", authorization => <<"Basic admin-secret">>
        },
        xmpp_domain => <<"chaterl.localhost">>,
        muc_domain => ?MUC,
        room_owner => <<"nearby-rooms">>,
        idle_ms => 86400000,
        interval_ms => Interval
    }.

room(Id) ->
    #{id => Id, precision => 7, created_at => {1, 0, 0}, last_active_at => {1, 0, 0}}.

idle(Rooms) ->
    meck:expect(geo_store, idle_rooms, fun(_, _) -> {ok, Rooms} end).

%% The idle window of the tick-started pass, recovered from its cutoff.
idle_window_ms() ->
    {Mega, S, Us} = meck:capture(first, geo_store, idle_rooms, '_', 1),
    Cutoff = (Mega * 1000000 + S) * 1000000 + Us,
    round((os:system_time(microsecond) - Cutoff) / 3600000000) * 3600000.

hist(Fun) ->
    [
        H
     || {_, {_, F, _}, _} = H <- meck:history(geo_store) ++ meck:history(geo_room_access), F =:= Fun
    ].

logged(Event) ->
    timer:sleep(20),
    [R || {E, R} <- ets:tab2list(?TABLE), E =:= Event].

wait_until(Fun, Ms) when Ms =< 0 ->
    case Fun() of
        true -> ok;
        false -> timeout
    end;
wait_until(Fun, Ms) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(20),
            wait_until(Fun, Ms - 20)
    end.
