-module(geo_reconcile_tests).

-include_lib("eunit/include/eunit.hrl").

%% logger handler callback
-export([log/2]).

-define(R1, <<"r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost">>).
-define(R2, <<"r_jamvwvbtr7auaq5khghvmatyiy@muc.chaterl.localhost">>).
-define(LOBBY, <<"lobby@muc.chaterl.localhost">>).
-define(FOREIGN, <<"r_nbb4vyrjjtcyurctiqll4i5p6l@muc.evil.example">>).
-define(OWNER, <<"nearby-rooms@chaterl.localhost">>).
-define(U1, <<"u0123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(U2, <<"u1123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(U3, <<"u2123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(U4, <<"u3123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(HANDLER, geo_reconcile_test_capture).
-define(TABLE, geo_reconcile_test_log).

%%% Pure rules -----------------------------------------------------------------------------

decide_test_() ->
    [
        ?_assertEqual(keep, geo_reconcile:decide({ok, ?R1}, ?R1, true)),
        ?_assertEqual(keep, geo_reconcile:decide({ok, ?R1}, ?R1, unknown)),
        ?_assertEqual(revoke, geo_reconcile:decide({ok, ?R2}, ?R1, true)),
        ?_assertEqual(revoke, geo_reconcile:decide({ok, ?R2}, ?R1, unknown)),
        ?_assertEqual(adopt, geo_reconcile:decide(none, ?R1, true)),
        ?_assertEqual(revoke, geo_reconcile:decide(none, ?R1, false)),
        ?_assertEqual(skip, geo_reconcile:decide(none, ?R1, unknown))
    ].

backoff_test_() ->
    [
        ?_assertEqual(5000, geo_reconcile:backoff_ms(1)),
        ?_assertEqual(10000, geo_reconcile:backoff_ms(2)),
        ?_assertEqual(20000, geo_reconcile:backoff_ms(3)),
        ?_assertEqual(160000, geo_reconcile:backoff_ms(6)),
        ?_assertEqual(300000, geo_reconcile:backoff_ms(7)),
        ?_assertEqual(300000, geo_reconcile:backoff_ms(8)),
        ?_assertEqual(300000, geo_reconcile:backoff_ms(1000))
    ].

not_running_test() ->
    ?assertEqual(undefined, whereis(geo_reconcile)),
    ?assertEqual(ok, geo_reconcile:request_sweep()),
    ?assertEqual(ok, geo_reconcile:room_loaded(?R1)),
    ?assertEqual({error, busy}, geo_reconcile:sweep_now()).

%%% Process behaviour ----------------------------------------------------------------------

reconcile_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        fun init_makes_no_admin_call/0,
        fun start_does_not_wait_for_the_admin_api/0,
        fun start_delay_triggers_one_sweep_and_request_sweep_another/0,
        fun non_cell_rooms_make_no_calls/0,
        fun non_pseudonym_members_and_owner_untouched/0,
        fun tracked_here_is_kept/0,
        fun tracked_elsewhere_is_revoked/0,
        fun tracked_elsewhere_failed_revoke_requeues/0,
        fun tracked_elsewhere_unavailable_revoke_requeues_and_retries/0,
        fun untracked_occupant_is_adopted/0,
        fun untracked_absent_is_revoked/0,
        fun untracked_occupancy_error_is_skipped/0,
        fun untracked_failed_revoke_is_not_requeued/0,
        fun busy_lock_is_counted_and_skipped/0,
        fun counts_and_done_event/0,
        fun revoke_gets_a_unit_deadline_ctx/0,
        fun room_not_found_is_dropped/0,
        fun list_members_error_is_logged_and_next_room_runs/0,
        fun unavailable_mid_room_backs_off_and_logs_once/0,
        fun list_rooms_unavailable_defers_once/0,
        fun list_rooms_bad_response_is_logged/0,
        fun on_load_logs_nothing_on_success/0,
        fun queue_dedupes/0,
        fun queue_full_logs_once/0,
        fun release_on_every_path/0,
        fun revoke_raising_is_contained/0,
        fun format_status_has_no_user_or_room/0,
        fun crash_exits_reconcile_failed_and_logs_no_jid/0,
        fun log_events_are_atoms_and_integers/0
    ]}.

setup() ->
    ok = meck:new(geo_xmpp_admin, []),
    ok = meck:new(geo_membership, []),
    ok = meck:new(geo_room_access, []),
    meck:expect(geo_xmpp_admin, list_rooms, 4, {ok, []}),
    meck:expect(geo_xmpp_admin, list_members, 3, {ok, []}),
    meck:expect(geo_xmpp_admin, list_occupants, 3, {ok, []}),
    meck:expect(geo_membership, acquire, 2, ok),
    meck:expect(geo_membership, release, 1, ok),
    meck:expect(geo_membership, current, 1, none),
    meck:expect(geo_membership, adopt, 2, ok),
    meck:expect(geo_membership, requeue, 2, ok),
    meck:expect(geo_room_access, revoke, 3, ok),
    ?TABLE = ets:new(?TABLE, [named_table, public, duplicate_bag]),
    ok = logger:add_handler(?HANDLER, ?MODULE, #{level => all}),
    start(3600000).

teardown(_Pid) ->
    _ = logger:remove_handler(?HANDLER),
    %% a test may have restarted (or crashed) the process: stop whatever is registered
    case whereis(geo_reconcile) of
        undefined -> ok;
        Running -> stop(Running)
    end,
    ets:delete(?TABLE),
    meck:unload().

log(#{msg := {report, Report}}, _Config) ->
    ets:insert(?TABLE, {event, Report}),
    ok;
log(_Event, _Config) ->
    ok.

cfg(Delay) ->
    #{
        admin => #{},
        xmpp_domain => <<"chaterl.localhost">>,
        muc_domain => <<"muc.chaterl.localhost">>,
        room_owner => <<"nearby-rooms">>,
        start_delay_ms => Delay
    }.

start(Delay) ->
    {ok, Pid} = geo_reconcile:start_link(cfg(Delay)),
    unlink(Pid),
    Pid.

stop(Pid) ->
    case is_process_alive(Pid) of
        true ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end;
        false ->
            ok
    end.

restart(Delay) ->
    stop(whereis(geo_reconcile)),
    start(Delay).

%%% Cases ----------------------------------------------------------------------------------

init_makes_no_admin_call() ->
    timer:sleep(100),
    ?assertEqual([], admin_calls(list_rooms)),
    ?assertEqual([], admin_calls(list_members)),
    ?assertEqual([], admin_calls(list_occupants)),
    ?assertEqual([], events()).

%% init/1 only arms a timer: start_link returns at once although listRooms would take seconds.
start_does_not_wait_for_the_admin_api() ->
    meck:expect(geo_xmpp_admin, list_rooms, fun(_, _, _, _) ->
        timer:sleep(1500),
        {ok, []}
    end),
    stop(whereis(geo_reconcile)),
    Start = erlang:monotonic_time(millisecond),
    Pid = start(0),
    ?assert(erlang:monotonic_time(millisecond) - Start < 500),
    ?assert(is_process_alive(Pid)).

start_delay_triggers_one_sweep_and_request_sweep_another() ->
    meck:expect(geo_xmpp_admin, list_rooms, 4, {ok, [?R1]}),
    restart(100),
    wait_until(fun() -> length(admin_calls(list_rooms)) =:= 1 end),
    wait_until(fun() -> events(reconcile_done) =/= [] end),
    %% a request while idle arms one more sweep, another while armed is absorbed
    ok = geo_reconcile:request_sweep(),
    ok = geo_reconcile:request_sweep(),
    wait_until(fun() -> length(events(reconcile_done)) =:= 2 end),
    timer:sleep(300),
    ?assertEqual(2, length(admin_calls(list_rooms))),
    %% the owner is the `from` of listRooms
    [[_, <<"muc.chaterl.localhost">>, ?OWNER, _] | _] = admin_calls(list_rooms).

non_cell_rooms_make_no_calls() ->
    meck:expect(
        geo_xmpp_admin,
        list_rooms,
        4,
        {ok, [
            ?LOBBY,
            ?FOREIGN,
            <<"g9_u4pruyd@muc.chaterl.localhost">>,
            <<"g7_u4pruyd@muc.chaterl.localhost">>
        ]}
    ),
    ?assertMatch({ok, #{rooms := 0, members := 0}}, geo_reconcile:sweep_now()),
    %% also when pushed by the on-load hook
    ok = geo_reconcile:room_loaded(?LOBBY),
    ok = geo_reconcile:room_loaded(?FOREIGN),
    timer:sleep(150),
    ?assertEqual([], admin_calls(list_members)),
    ?assertEqual([], admin_calls(list_occupants)),
    ?assertEqual([], mod_calls(geo_membership, acquire)),
    ?assertEqual([], mod_calls(geo_room_access, revoke)).

non_pseudonym_members_and_owner_untouched() ->
    members(?R1, [
        ?OWNER,
        <<"alice@chaterl.localhost">>,
        <<"U0123456789abcdef0123456789abcdef@chaterl.localhost">>,
        <<"u0123456789abcdef0123456789abcdef@other.example">>,
        <<"u0123456789abcdef@chaterl.localhost">>,
        ?U1
    ]),
    listed([?R1]),
    ?assertMatch({ok, #{members := 1}}, geo_reconcile:sweep_now()),
    ?assertEqual([[?U1]], [[U] || [U, _Deadline] <- mod_calls(geo_membership, acquire)]),
    ?assertEqual([[?U1]], mod_calls(geo_membership, release)),
    ?assertEqual([[?U1]], [[U] || [_, _, U] <- mod_calls(geo_room_access, revoke)]).

tracked_here_is_kept() ->
    members(?R1, [?U1]),
    listed([?R1]),
    meck:expect(geo_membership, current, 1, {ok, ?R1}),
    ?assertMatch({ok, #{kept := 1, revoked := 0}}, geo_reconcile:sweep_now()),
    ?assertEqual([], admin_calls(list_occupants)),
    ?assertEqual([], mod_calls(geo_room_access, revoke)),
    ?assertEqual([], mod_calls(geo_membership, adopt)).

tracked_elsewhere_is_revoked() ->
    members(?R1, [?U1]),
    listed([?R1]),
    meck:expect(geo_membership, current, 1, {ok, ?R2}),
    ?assertMatch({ok, #{revoked := 1, kept := 0}}, geo_reconcile:sweep_now()),
    ?assertEqual([[?R1, ?U1]], [[R, U] || [_, R, U] <- mod_calls(geo_room_access, revoke)]),
    ?assertEqual([], admin_calls(list_occupants)),
    ?assertEqual([], mod_calls(geo_membership, requeue)).

tracked_elsewhere_failed_revoke_requeues() ->
    members(?R1, [?U1]),
    listed([?R1]),
    meck:expect(geo_membership, current, 1, {ok, ?R2}),
    meck:expect(geo_room_access, revoke, 3, {error, failed}),
    ?assertMatch({ok, #{revoked := 0, failed := 1}}, geo_reconcile:sweep_now()),
    ?assertEqual([[?U1, [?R1]]], mod_calls(geo_membership, requeue)).

tracked_elsewhere_unavailable_revoke_requeues_and_retries() ->
    members(?R1, [?U1]),
    meck:expect(geo_membership, current, 1, {ok, ?R2}),
    meck:expect(geo_room_access, revoke, 3, {error, unavailable}),
    ok = geo_reconcile:room_loaded(?R1),
    wait_until(fun() -> mod_calls(geo_room_access, revoke) =/= [] end),
    wait_until(fun() -> maps:get(attempt, sys:get_state(whereis(geo_reconcile))) =:= 1 end),
    ?assertEqual([[?U1, [?R1]]], mod_calls(geo_membership, requeue)),
    %% the room is back at the front
    #{queue := Queue} = sys:get_state(whereis(geo_reconcile)),
    ?assertEqual([?R1], queue:to_list(Queue)).

untracked_occupant_is_adopted() ->
    members(?R1, [?U1]),
    listed([?R1]),
    meck:expect(geo_xmpp_admin, list_occupants, 3, {ok, [?U1]}),
    ?assertMatch({ok, #{adopted := 1, revoked := 0}}, geo_reconcile:sweep_now()),
    ?assertEqual([[?U1, ?R1]], mod_calls(geo_membership, adopt)),
    ?assertEqual([], mod_calls(geo_room_access, revoke)).

untracked_absent_is_revoked() ->
    members(?R1, [?U1]),
    listed([?R1]),
    meck:expect(geo_xmpp_admin, list_occupants, 3, {ok, [?U2]}),
    ?assertMatch({ok, #{adopted := 0, revoked := 1}}, geo_reconcile:sweep_now()),
    ?assertEqual([], mod_calls(geo_membership, adopt)),
    ?assertEqual([[?R1, ?U1]], [[R, U] || [_, R, U] <- mod_calls(geo_room_access, revoke)]).

%% Occupancy unknown: fail safe, nobody is revoked or adopted.
untracked_occupancy_error_is_skipped() ->
    members(?R1, [?U1]),
    listed([?R1]),
    meck:expect(geo_xmpp_admin, list_occupants, 3, {error, bad_response}),
    ?assertMatch({ok, #{skipped := 1, revoked := 0, adopted := 0}}, geo_reconcile:sweep_now()),
    ?assertEqual([], mod_calls(geo_room_access, revoke)),
    ?assertEqual([], mod_calls(geo_membership, adopt)),
    ?assertMatch(
        [#{step := list_occupants, reason := bad_response}], events(reconcile_failed)
    ).

untracked_failed_revoke_is_not_requeued() ->
    members(?R1, [?U1]),
    listed([?R1]),
    meck:expect(geo_room_access, revoke, 3, {error, failed}),
    ?assertMatch({ok, #{failed := 1, revoked := 0}}, geo_reconcile:sweep_now()),
    ?assertEqual([], mod_calls(geo_membership, requeue)).

busy_lock_is_counted_and_skipped() ->
    members(?R1, [?U1]),
    listed([?R1]),
    meck:expect(geo_membership, acquire, 2, {error, busy}),
    ?assertMatch({ok, #{busy := 1, members := 1}}, geo_reconcile:sweep_now()),
    ?assertEqual([], admin_calls(list_occupants)),
    ?assertEqual([], mod_calls(geo_room_access, revoke)),
    ?assertEqual([], mod_calls(geo_membership, current)),
    %% no lock was granted, so none is released
    ?assertEqual([], mod_calls(geo_membership, release)).

counts_and_done_event() ->
    meck:expect(geo_xmpp_admin, list_members, 3, {ok, [?U1, ?U2, ?U3, ?U4]}),
    listed([?R1]),
    meck:expect(geo_membership, current, fun
        (?U1) -> {ok, ?R1};
        (?U2) -> {ok, ?R2};
        (_) -> none
    end),
    meck:expect(geo_xmpp_admin, list_occupants, 3, {ok, [?U3]}),
    Expected = #{
        rooms => 1,
        members => 4,
        kept => 1,
        adopted => 1,
        revoked => 2,
        failed => 0,
        busy => 0,
        skipped => 0
    },
    ?assertEqual({ok, Expected}, geo_reconcile:sweep_now()),
    ?assertEqual([Expected#{event => reconcile_done}], events(reconcile_done)),
    %% a second sweep starts from zero counts
    ?assertEqual({ok, Expected}, geo_reconcile:sweep_now()).

revoke_gets_a_unit_deadline_ctx() ->
    members(?R1, [?U1]),
    listed([?R1]),
    Before = erlang:monotonic_time(millisecond),
    {ok, _} = geo_reconcile:sweep_now(),
    [[Ctx, ?R1, ?U1]] = mod_calls(geo_room_access, revoke),
    ?assertMatch(
        #{
            xmpp_domain := <<"chaterl.localhost">>,
            muc_domain := <<"muc.chaterl.localhost">>,
            room_owner := <<"nearby-rooms">>
        },
        Ctx
    ),
    #{deadline := Deadline} = Ctx,
    ?assert(Deadline >= Before + 3500),
    ?assert(Deadline =< erlang:monotonic_time(millisecond) + 4000).

room_not_found_is_dropped() ->
    listed([?R1]),
    meck:expect(geo_xmpp_admin, list_members, 3, {error, room_not_found}),
    ?assertMatch({ok, #{rooms := 1, members := 0, failed := 0}}, geo_reconcile:sweep_now()),
    ?assertEqual([], events(reconcile_failed)),
    ?assertEqual([], events(reconcile_deferred)).

list_members_error_is_logged_and_next_room_runs() ->
    listed([?R1, ?R2]),
    meck:expect(geo_xmpp_admin, list_members, fun
        (_, ?R1, _) -> {error, unauthorized};
        (_, ?R2, _) -> {ok, [?U1]}
    end),
    ?assertMatch({ok, #{rooms := 2, failed := 1, revoked := 1}}, geo_reconcile:sweep_now()),
    ?assertMatch([#{step := list_members, reason := unauthorized}], events(reconcile_failed)).

%% MongooseIM goes away in the middle of a room: the room goes back to the front, the retry is
%% scheduled with the backoff, one warning per streak, and a success resets everything.
unavailable_mid_room_backs_off_and_logs_once() ->
    Pid = whereis(geo_reconcile),
    members(?R1, [?U1]),
    meck:expect(geo_xmpp_admin, list_members, 3, {error, unavailable}),
    ok = geo_reconcile:room_loaded(?R1),
    wait_until(fun() -> maps:get(attempt, sys:get_state(Pid)) =:= 1 end),
    #{work_t := T1, queue := Q1} = sys:get_state(Pid),
    ?assertEqual([?R1], queue:to_list(Q1)),
    ?assert(erlang:read_timer(T1) > 4000),
    ?assert(erlang:read_timer(T1) =< 5000),
    fire_work(Pid),
    #{work_t := T2, attempt := 2} = sys:get_state(Pid),
    ?assert(erlang:read_timer(T2) > 9000),
    ?assert(erlang:read_timer(T2) =< 10000),
    ?assertEqual([#{event => reconcile_deferred, retry_in_ms => 5000}], events(reconcile_deferred)),
    %% MongooseIM is back
    meck:expect(geo_xmpp_admin, list_members, 3, {ok, [?U1]}),
    fire_work(Pid),
    wait_until(fun() -> mod_calls(geo_room_access, revoke) =/= [] end),
    wait_until(fun() ->
        #{attempt := A, deferred := D, qlen := Len} = sys:get_state(Pid),
        {A, D, Len} =:= {0, false, 0}
    end),
    %% a new streak is announced again
    meck:expect(geo_xmpp_admin, list_members, 3, {error, unavailable}),
    ok = geo_reconcile:room_loaded(?R1),
    wait_until(fun() -> length(events(reconcile_deferred)) =:= 2 end).

list_rooms_unavailable_defers_once() ->
    meck:expect(geo_xmpp_admin, list_rooms, 4, {error, unavailable}),
    ?assertEqual({error, unavailable}, geo_reconcile:sweep_now()),
    ?assertEqual({error, unavailable}, geo_reconcile:sweep_now()),
    ?assertEqual([#{event => reconcile_deferred, retry_in_ms => 5000}], events(reconcile_deferred)),
    #{list_t := T, attempt := 2} = sys:get_state(whereis(geo_reconcile)),
    ?assert(is_reference(T)),
    ?assert(erlang:read_timer(T) > 9000),
    ?assertEqual([], events(reconcile_done)).

list_rooms_bad_response_is_logged() ->
    meck:expect(geo_xmpp_admin, list_rooms, 4, {error, bad_response}),
    ?assertEqual({error, unavailable}, geo_reconcile:sweep_now()),
    ?assertEqual(
        [#{event => reconcile_failed, step => list_rooms, reason => bad_response}],
        events(reconcile_failed)
    ),
    ?assertEqual([], events(reconcile_deferred)).

%% A reconcile triggered by a room load is silent (no summary, no events) when all goes well.
on_load_logs_nothing_on_success() ->
    members(?R1, [?U1]),
    ok = geo_reconcile:room_loaded(?R1),
    wait_until(fun() -> mod_calls(geo_room_access, revoke) =/= [] end),
    timer:sleep(100),
    ?assertEqual([], events()),
    ?assertEqual([[?R1, ?U1]], [[R, U] || [_, R, U] <- mod_calls(geo_room_access, revoke)]).

queue_dedupes() ->
    Pid = whereis(geo_reconcile),
    ok = sys:suspend(Pid),
    [ok = geo_reconcile:room_loaded(?R1) || _ <- lists:seq(1, 3)],
    ok = geo_reconcile:room_loaded(?R2),
    ok = geo_reconcile:room_loaded(?R1),
    ok = sys:resume(Pid),
    wait_until(fun() -> length(admin_calls(list_members)) =:= 2 end),
    timer:sleep(100),
    ?assertEqual([?R1, ?R2], [R || [_, R, _] <- admin_calls(list_members)]).

queue_full_logs_once() ->
    Pid = whereis(geo_reconcile),
    ok = sys:suspend(Pid),
    [ok = geo_reconcile:room_loaded(cell_room(N)) || N <- lists:seq(1, 4097)],
    [ok = geo_reconcile:room_loaded(cell_room(N)) || N <- lists:seq(4098, 4100)],
    ok = sys:resume(Pid),
    #{qlen := Len} = sys:get_state(Pid),
    ?assert(Len =< 4096),
    ?assertEqual(
        [#{event => reconcile_queue_full, dropped => 1}], events(reconcile_queue_full)
    ).

%% The lock is released after every unit that got it, whatever the outcome.
release_on_every_path() ->
    members(?R1, [?U1]),
    listed([?R1]),
    Scenario = fun(Setup) ->
        meck:reset(geo_membership),
        Setup(),
        {ok, _} = geo_reconcile:sweep_now(),
        ?assertEqual(
            length(mod_calls(geo_membership, acquire)),
            length(mod_calls(geo_membership, release))
        )
    end,
    Reset = fun() ->
        meck:expect(geo_membership, current, 1, none),
        meck:expect(geo_xmpp_admin, list_occupants, 3, {ok, []}),
        meck:expect(geo_room_access, revoke, 3, ok)
    end,
    Scenario(fun() ->
        Reset(),
        meck:expect(geo_membership, current, 1, {ok, ?R1})
    end),
    Scenario(fun() ->
        Reset(),
        meck:expect(geo_xmpp_admin, list_occupants, 3, {ok, [?U1]})
    end),
    Scenario(fun() -> Reset() end),
    Scenario(fun() ->
        Reset(),
        meck:expect(geo_room_access, revoke, 3, {error, failed})
    end),
    Scenario(fun() ->
        Reset(),
        meck:expect(geo_xmpp_admin, list_occupants, 3, {error, bad_response})
    end),
    Scenario(fun() ->
        Reset(),
        meck:expect(geo_xmpp_admin, list_occupants, fun(_, _, _) -> error(boom) end)
    end),
    Scenario(fun() ->
        Reset(),
        meck:expect(geo_room_access, revoke, fun(_, _, _) -> error(boom) end)
    end),
    Scenario(fun() ->
        Reset(),
        meck:expect(geo_membership, adopt, 2, {error, unavailable}),
        meck:expect(geo_xmpp_admin, list_occupants, 3, {ok, [?U1]})
    end).

%% A raising revoke/3 is contained: counted as failed, lock released, process alive, and only the
%% exception class (an atom) is logged.
revoke_raising_is_contained() ->
    Pid = whereis(geo_reconcile),
    members(?R1, [?U1, ?U2]),
    listed([?R1]),
    meck:expect(geo_room_access, revoke, fun(_, _, _) -> error({boom, ?U1}) end),
    ?assertMatch({ok, #{failed := 2, members := 2}}, geo_reconcile:sweep_now()),
    ?assertEqual(2, length(mod_calls(geo_membership, release))),
    ?assert(is_process_alive(Pid)),
    ?assertEqual(
        [
            #{event => reconcile_failed, step => unit, reason => error},
            #{event => reconcile_failed, step => unit, reason => error}
        ],
        events(reconcile_failed)
    ),
    ?assertEqual(nomatch, string:find(printed(events()), "boom")).

format_status_has_no_user_or_room() ->
    Pid = whereis(geo_reconcile),
    %% keep rooms in the queue: the room is unavailable and waits for its backoff
    meck:expect(geo_xmpp_admin, list_members, 3, {error, unavailable}),
    ok = geo_reconcile:room_loaded(?R1),
    ok = geo_reconcile:room_loaded(?R2),
    wait_until(fun() -> maps:get(attempt, sys:get_state(Pid)) =:= 1 end),
    Text = printed(sys:get_status(Pid)),
    assert_clean(Text),
    ?assertNotEqual(nomatch, string:find(Text, "queued")),
    Redacted = geo_reconcile:format_status(#{
        state => sys:get_state(Pid),
        message => {room_loaded, ?R1},
        reason => {badmatch, ?U1, ?R1},
        log => [{in, {room_loaded, ?R1}}]
    }),
    assert_clean(printed(Redacted)),
    ?assertMatch(
        #{
            state := #{queued := 2, attempt := 1, sweeping := false},
            message := redacted,
            reason := redacted,
            log := []
        },
        Redacted
    ).

%% A callback that fails exits with a bare atom; the crash report holds no user or room.
crash_exits_reconcile_failed_and_logs_no_jid() ->
    Pid = whereis(geo_reconcile),
    members(?R1, [?U1]),
    meck:expect(geo_membership, current, 1, {ok, ?R1}),
    %% counts is not a map any more: bumping it raises inside the callback
    sys:replace_state(Pid, fun(S) -> S#{counts := {not_counts, ?U1, ?R1}} end),
    Ref = monitor(process, Pid),
    ok = geo_reconcile:room_loaded(?R1),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(reconcile_failed, Reason)
    after 3000 -> error(not_crashed)
    end,
    timer:sleep(100),
    Text = printed(events()),
    assert_clean(Text),
    %% the terminate report was logged, with the reason redacted (proves the scan looked at
    %% something)
    ?assertNotEqual(nomatch, string:find(Text, "redacted")).

log_events_are_atoms_and_integers() ->
    members(?R1, [?U1, ?U2]),
    listed([?R1]),
    meck:expect(geo_xmpp_admin, list_occupants, 3, {error, bad_response}),
    {ok, _} = geo_reconcile:sweep_now(),
    meck:expect(geo_xmpp_admin, list_rooms, 4, {error, unavailable}),
    {error, unavailable} = geo_reconcile:sweep_now(),
    Events = events(),
    ?assert(length(Events) >= 3),
    lists:foreach(
        fun(Event) ->
            maps:foreach(
                fun(K, V) ->
                    ?assert(is_atom(K)),
                    ?assert(is_atom(V) orelse is_integer(V))
                end,
                Event
            )
        end,
        Events
    ),
    assert_clean(printed(Events)).

%%% Helpers --------------------------------------------------------------------------------

members(Room, Users) ->
    meck:expect(geo_xmpp_admin, list_members, fun(_, R, _) ->
        case R of
            Room -> {ok, Users};
            _ -> {ok, []}
        end
    end).

listed(Rooms) ->
    meck:expect(geo_xmpp_admin, list_rooms, 4, {ok, Rooms}).

admin_calls(Fun) ->
    mod_calls(geo_xmpp_admin, Fun).

mod_calls(Mod, Fun) ->
    [Args || {_Pid, {M, F, Args}, _Ret} <- meck:history(Mod), M =:= Mod, F =:= Fun].

events() ->
    [E || {event, E} <- ets:tab2list(?TABLE), is_reconcile(E)].

events(Name) ->
    [E || E = #{event := N} <- events(), N =:= Name].

%% Only the reconcile events (other tests' stray logs are not ours).
is_reconcile(#{event := Event}) ->
    lists:prefix("reconcile_", atom_to_list(Event));
is_reconcile(#{label := {gen_server, terminate}}) ->
    true;
is_reconcile(_) ->
    false.

assert_clean(Text) ->
    ?assertEqual(nomatch, string:find(Text, "chaterl.localhost")),
    ?assertEqual(nomatch, re:run(Text, "r_[a-z2-7]{26}", [{capture, none}])),
    ?assertEqual(nomatch, string:find(Text, "u0123456789")).

printed(Term) ->
    lists:flatten(io_lib:format("~0p", [Term])).

%% Cancel the armed work timer and run the work step now.
fire_work(Pid) ->
    #{work_t := Ref} = sys:get_state(Pid),
    true = is_reference(Ref),
    _ = erlang:cancel_timer(Ref),
    Pid ! {timer, work},
    _ = sys:get_state(Pid),
    ok.

wait_until(Fun) ->
    wait_until(Fun, 100).

wait_until(Fun, 0) ->
    ?assert(Fun());
wait_until(Fun, N) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(50),
            wait_until(Fun, N - 1)
    end.

%% A valid, distinct opaque cell room for N.
cell_room(N) ->
    Alphabet = <<"abcdefghijklmnopqrstuvwxyz234567">>,
    Chars = <<<<(binary:at(Alphabet, (N bsr (5 * I)) band 31))>> || I <- lists:seq(25, 0, -1)>>,
    <<"r_", Chars/binary, "@muc.chaterl.localhost">>.
