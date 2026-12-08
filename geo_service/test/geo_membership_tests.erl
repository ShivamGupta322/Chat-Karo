-module(geo_membership_tests).

-include_lib("eunit/include/eunit.hrl").

%% logger handler callback
-export([log/2]).

-define(U1, <<"u0123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(U2, <<"u1123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(A, <<"r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost">>).
-define(B, <<"r_jamvwvbtr7auaq5khghvmatyiy@muc.chaterl.localhost">>).
-define(C, <<"r_onaamr6ecnpwtuts625b2ua4c7@muc.chaterl.localhost">>).
-define(HANDLER, geo_membership_test_capture).
-define(TABLE, geo_membership_test_log).

%%% Pure entry logic -----------------------------------------------------------------------

settle_none_test() ->
    ?assertEqual(
        {#{current => ?A, pending => [], active_ms => 7}, []},
        geo_membership:settle_entry(none, ?A, 7)
    ).

settle_same_room_returns_pending_keeps_current_test() ->
    Entry = #{current => ?A, pending => [?B], active_ms => 1},
    ?assertEqual(
        {#{current => ?A, pending => [], active_ms => 9}, [?B]},
        geo_membership:settle_entry(Entry, ?A, 9)
    ).

settle_move_revokes_old_then_pending_test() ->
    Entry = #{current => ?A, pending => [?B], active_ms => 1},
    ?assertEqual(
        {#{current => ?C, pending => [], active_ms => -5}, [?A, ?B]},
        geo_membership:settle_entry(Entry, ?C, -5)
    ).

settle_move_dedupes_test() ->
    Entry = #{current => ?A, pending => [?B, ?A, ?B], active_ms => 1},
    {_, Revoke} = geo_membership:settle_entry(Entry, ?C, 2),
    ?assertEqual([?A, ?B], Revoke).

settle_pending_containing_target_does_not_return_it_test() ->
    Entry = #{current => ?A, pending => [?B, ?C], active_ms => 1},
    {Entry1, Revoke} = geo_membership:settle_entry(Entry, ?C, 3),
    ?assertEqual([?A, ?B], Revoke),
    ?assertEqual(#{current => ?C, pending => [], active_ms => 3}, Entry1).

requeue_skips_current_and_duplicates_test() ->
    Entry = #{current => ?A, pending => [?B], active_ms => 4},
    ?assertEqual(
        {#{current => ?A, pending => [?B, ?C], active_ms => 4}, 0},
        geo_membership:requeue_entry(Entry, [?A, ?B, ?C, ?C], 16)
    ).

requeue_cap_keeps_newest_test() ->
    Rooms = [room(N) || N <- lists:seq(1, 20)],
    Entry = #{current => ?A, pending => [], active_ms => 0},
    {#{pending := Pending}, Dropped} = geo_membership:requeue_entry(Entry, Rooms, 16),
    ?assertEqual(4, Dropped),
    ?assertEqual(lists:nthtail(4, Rooms), Pending),
    ?assertEqual(16, length(Pending)).

requeue_cap_counts_existing_pending_test() ->
    Old = [room(N) || N <- lists:seq(1, 16)],
    Entry = #{current => ?A, pending => Old, active_ms => 0},
    {#{pending := Pending}, Dropped} = geo_membership:requeue_entry(Entry, [?B], 16),
    ?assertEqual(1, Dropped),
    ?assertEqual(tl(Old) ++ [?B], Pending).

%%% Process behaviour ----------------------------------------------------------------------

membership_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        fun different_users_independent/0,
        fun same_user_fifo/0,
        fun holder_kill_releases/0,
        fun waiter_past_deadline_is_busy_and_cancelled/0,
        fun fifth_waiter_is_busy_at_once/0,
        fun release_from_non_holder_ignored/0,
        fun settle_requeue_current_round_trip/0,
        fun requeue_without_entry_is_unavailable/0,
        fun requeue_cap_logs_one_atom_only_warning/0,
        fun adopt_without_row_records_current/0,
        fun adopt_existing_row_is_unchanged/0,
        fun settle_and_adopt_set_active_ms/0,
        fun refresh_only_on_matching_current/0,
        fun forget_refuses_other_current_or_pending/0,
        fun prune_pending_removes_only_listed/0,
        fun expiry_candidates_stale_and_pending_never_fresh/0,
        fun expiry_candidates_respects_max_and_negative_cutoffs/0,
        fun oldest_orders_by_active_ms/0,
        fun size_counts_rows/0,
        fun reads_survive_owner_restart/0,
        fun mutations_while_owner_down_are_unavailable/0,
        fun init_requests_a_sweep/0,
        fun format_status_has_no_user_or_room/0,
        fun crash_reports_hold_no_user_or_room/0
    ]}.

setup() ->
    {ok, Pid} = geo_membership:start_link(),
    unlink(Pid),
    ?TABLE = ets:new(?TABLE, [named_table, public, bag]),
    ok = logger:add_handler(?HANDLER, ?MODULE, #{level => all}),
    Pid.

teardown(Pid) ->
    _ = logger:remove_handler(?HANDLER),
    ets:delete(?TABLE),
    case is_process_alive(Pid) of
        true -> stop(Pid);
        false -> ok
    end,
    wait_table_gone(50).

%% The table dies with its owner, slightly after the exit signal.
wait_table_gone(0) ->
    error(table_not_deleted);
wait_table_gone(N) ->
    case ets:whereis(geo_membership) of
        undefined ->
            ok;
        _ ->
            timer:sleep(10),
            wait_table_gone(N - 1)
    end.

stop(Pid) ->
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

log(Event, _Config) ->
    ets:insert(?TABLE, {event, Event}),
    ok.

different_users_independent() ->
    Holder = spawn_worker(?U1, deadline(5000), h1),
    ?assertEqual({h1, ok}, await(h1)),
    ?assertEqual(ok, geo_membership:acquire(?U2, deadline(5000))),
    ok = geo_membership:release(?U2),
    done(Holder).

same_user_fifo() ->
    Holder = spawn_worker(?U1, deadline(5000), h),
    {h, ok} = await(h),
    W1 = spawn_worker(?U1, deadline(5000), w1),
    timer:sleep(30),
    W2 = spawn_worker(?U1, deadline(5000), w2),
    timer:sleep(30),
    ?assertEqual(none, poll(w1)),
    done(Holder),
    ?assertEqual({w1, ok}, await(w1)),
    ?assertEqual(none, poll(w2)),
    done(W1),
    ?assertEqual({w2, ok}, await(w2)),
    done(W2).

holder_kill_releases() ->
    Holder = spawn_worker(?U1, deadline(5000), h),
    {h, ok} = await(h),
    _W = spawn_worker(?U1, deadline(5000), w),
    timer:sleep(30),
    exit(Holder, kill),
    ?assertEqual({w, ok}, await(w)).

waiter_past_deadline_is_busy_and_cancelled() ->
    Holder = spawn_worker(?U1, deadline(5000), h),
    {h, ok} = await(h),
    %% 450 ms left, 250 ms margin: the call times out after about 200 ms.
    ?assertEqual({error, busy}, geo_membership:acquire(?U1, deadline(450))),
    W = spawn_worker(?U1, deadline(5000), w),
    timer:sleep(30),
    done(Holder),
    %% The timed-out caller was removed (and holds nothing), so the next waiter gets the lock.
    ?assertEqual({w, ok}, await(w)),
    done(W).

%% A deadline within the margin does not even call.
deadline_inside_margin_is_busy_test() ->
    ?assertEqual({error, busy}, geo_membership:acquire(?U1, deadline(100))).

fifth_waiter_is_busy_at_once() ->
    Holder = spawn_worker(?U1, deadline(5000), h),
    {h, ok} = await(h),
    Waiters = [spawn_worker(?U1, deadline(5000), {w, N}) || N <- lists:seq(1, 4)],
    timer:sleep(100),
    Start = erlang:monotonic_time(millisecond),
    ?assertEqual({error, busy}, geo_membership:acquire(?U1, deadline(5000))),
    ?assert(erlang:monotonic_time(millisecond) - Start < 150),
    done(Holder),
    lists:foreach(
        fun({N, Pid}) ->
            ?assertEqual({{w, N}, ok}, await({w, N})),
            done(Pid)
        end,
        lists:zip([1, 2, 3, 4], Waiters)
    ).

release_from_non_holder_ignored() ->
    Holder = spawn_worker(?U1, deadline(5000), h),
    {h, ok} = await(h),
    ok = geo_membership:release(?U1),
    ?assertEqual({error, busy}, geo_membership:acquire(?U1, deadline(600))),
    done(Holder).

settle_requeue_current_round_trip() ->
    ?assertEqual(none, geo_membership:current(?U1)),
    ?assertEqual({ok, []}, geo_membership:settle(?U1, ?A)),
    ?assertEqual({ok, ?A}, geo_membership:current(?U1)),
    ?assertEqual({ok, [?A]}, geo_membership:settle(?U1, ?B)),
    ?assertEqual({ok, ?B}, geo_membership:current(?U1)),
    ?assertEqual(ok, geo_membership:requeue(?U1, [?A])),
    ?assertEqual({ok, [?A]}, geo_membership:settle(?U1, ?B)),
    ?assertEqual(ok, geo_membership:requeue(?U1, [?A])),
    ?assertEqual({ok, [?B, ?A]}, geo_membership:settle(?U1, ?C)),
    %% another user is unaffected
    ?assertEqual(none, geo_membership:current(?U2)).

requeue_without_entry_is_unavailable() ->
    ?assertEqual({error, unavailable}, geo_membership:requeue(?U1, [?A])).

requeue_cap_logs_one_atom_only_warning() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    ok = geo_membership:requeue(?U1, [room(N) || N <- lists:seq(1, 20)]),
    timer:sleep(30),
    Reports = [R || #{msg := {report, #{event := membership_pending_dropped} = R}} <- events()],
    ?assertEqual([#{event => membership_pending_dropped, count => 4}], Reports).

adopt_without_row_records_current() ->
    ?assertEqual(ok, geo_membership:adopt(?U1, ?A)),
    ?assertEqual({ok, ?A}, geo_membership:current(?U1)),
    %% pending is empty: a later settle elsewhere revokes exactly this room
    ?assertEqual({ok, [?A]}, geo_membership:settle(?U1, ?B)).

adopt_existing_row_is_unchanged() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    ok = geo_membership:requeue(?U1, [?C]),
    ?assertEqual({error, exists}, geo_membership:adopt(?U1, ?B)),
    ?assertEqual({ok, ?A}, geo_membership:current(?U1)),
    ?assertEqual({ok, [?C]}, geo_membership:settle(?U1, ?A)).

settle_and_adopt_set_active_ms() ->
    Before = erlang:monotonic_time(millisecond),
    {ok, []} = geo_membership:settle(?U1, ?A),
    ok = geo_membership:adopt(?U2, ?B),
    After = erlang:monotonic_time(millisecond),
    {ok, #{current := ?A, pending := [], active_ms := T1}} = geo_membership:entry(?U1),
    {ok, #{current := ?B, pending := [], active_ms := T2}} = geo_membership:entry(?U2),
    ?assert(T1 >= Before andalso T1 =< After),
    ?assert(T2 >= Before andalso T2 =< After),
    %% a settle in the same room moves the time forward and keeps the room
    timer:sleep(5),
    {ok, []} = geo_membership:settle(?U1, ?A),
    {ok, #{active_ms := T3}} = geo_membership:entry(?U1),
    ?assert(T3 > T1),
    %% requeue keeps it
    ok = geo_membership:requeue(?U1, [?C]),
    ?assertMatch({ok, #{active_ms := T3, pending := [?C]}}, geo_membership:entry(?U1)),
    ?assertEqual({ok, ?A}, geo_membership:current(?U1)).

refresh_only_on_matching_current() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    {ok, #{active_ms := T1}} = geo_membership:entry(?U1),
    timer:sleep(5),
    ?assertEqual({error, changed}, geo_membership:refresh(?U1, ?B)),
    ?assertMatch({ok, #{active_ms := T1}}, geo_membership:entry(?U1)),
    ?assertEqual({error, changed}, geo_membership:refresh(?U2, ?A)),
    ?assertEqual(ok, geo_membership:refresh(?U1, ?A)),
    {ok, #{active_ms := T2, current := ?A}} = geo_membership:entry(?U1),
    ?assert(T2 > T1).

forget_refuses_other_current_or_pending() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    ?assertEqual({error, changed}, geo_membership:forget(?U1, ?B)),
    ok = geo_membership:requeue(?U1, [?C]),
    ?assertEqual({error, changed}, geo_membership:forget(?U1, ?A)),
    ?assertEqual({ok, ?A}, geo_membership:current(?U1)),
    ok = geo_membership:prune_pending(?U1, [?C]),
    ?assertEqual(ok, geo_membership:forget(?U1, ?A)),
    ?assertEqual(none, geo_membership:current(?U1)),
    ?assertEqual({error, changed}, geo_membership:forget(?U1, ?A)).

prune_pending_removes_only_listed() ->
    ?assertEqual(ok, geo_membership:prune_pending(?U1, [?A])),
    ?assertEqual(none, geo_membership:entry(?U1)),
    {ok, []} = geo_membership:settle(?U1, ?A),
    ok = geo_membership:requeue(?U1, [?B, ?C]),
    ?assertEqual(ok, geo_membership:prune_pending(?U1, [?B, room(9)])),
    ?assertMatch({ok, #{pending := [?C], current := ?A}}, geo_membership:entry(?U1)).

expiry_candidates_stale_and_pending_never_fresh() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    {ok, #{active_ms := T}} = geo_membership:entry(?U1),
    %% idle since before T + 1: a candidate; cutoff T: active_ms < T is false, not one
    ?assertEqual([{?U1, ?A}], geo_membership:expiry_candidates(T + 1, 10)),
    ?assertEqual([], geo_membership:expiry_candidates(T, 10)),
    ?assertEqual([], geo_membership:expiry_candidates(T - 1000, 10)),
    %% pending revokes make a fresh row a candidate
    ok = geo_membership:requeue(?U1, [?B]),
    ?assertEqual([{?U1, ?A}], geo_membership:expiry_candidates(T - 1000, 10)).

expiry_candidates_respects_max_and_negative_cutoffs() ->
    lists:foreach(fun(N) -> {ok, []} = geo_membership:settle(user(N), ?A) end, lists:seq(1, 5)),
    Future = erlang:monotonic_time(millisecond) + 100000,
    ?assertEqual(3, length(geo_membership:expiry_candidates(Future, 3))),
    ?assertEqual(5, length(geo_membership:expiry_candidates(Future, 50))),
    %% monotonic time may be negative on the owner's clock: negative cutoffs just work
    ?assertEqual([], geo_membership:expiry_candidates(-9000000000000000, 50)),
    ?assertEqual(5, length(geo_membership:expiry_candidates(9000000000000000, 50))).

oldest_orders_by_active_ms() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    timer:sleep(3),
    {ok, []} = geo_membership:settle(?U2, ?B),
    timer:sleep(3),
    {ok, []} = geo_membership:settle(user(3), ?C),
    ?assertEqual([], geo_membership:oldest(0)),
    ?assertEqual([{?U1, ?A}], geo_membership:oldest(1)),
    ?assertEqual([{?U1, ?A}, {?U2, ?B}], geo_membership:oldest(2)),
    ?assertEqual([{?U1, ?A}, {?U2, ?B}, {user(3), ?C}], geo_membership:oldest(10)),
    %% a refresh makes the user the newest
    ok = geo_membership:refresh(?U1, ?A),
    ?assertEqual([{?U2, ?B}], geo_membership:oldest(1)).

size_counts_rows() ->
    ?assertEqual(0, geo_membership:size()),
    {ok, []} = geo_membership:settle(?U1, ?A),
    ok = geo_membership:adopt(?U2, ?B),
    ?assertEqual(2, geo_membership:size()),
    ok = geo_membership:forget(?U2, ?B),
    ?assertEqual(1, geo_membership:size()).

reads_survive_owner_restart() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    stop(whereis(geo_membership)),
    wait_table_gone(50),
    ?assertEqual(none, geo_membership:entry(?U1)),
    ?assertEqual(none, geo_membership:current(?U1)),
    ?assertEqual([], geo_membership:expiry_candidates(9000000000000000, 10)),
    ?assertEqual([], geo_membership:oldest(10)),
    ?assertEqual(0, geo_membership:size()).

mutations_while_owner_down_are_unavailable() ->
    stop(whereis(geo_membership)),
    wait_table_gone(50),
    ?assertEqual({error, unavailable}, geo_membership:refresh(?U1, ?A)),
    ?assertEqual({error, unavailable}, geo_membership:forget(?U1, ?A)),
    ?assertEqual({error, unavailable}, geo_membership:prune_pending(?U1, [?A])).

%% init/1 asks geo_reconcile for a sweep (the table is empty again). A dummy registered
%% process stands in for it.
init_requests_a_sweep() ->
    stop(whereis(geo_membership)),
    wait_table_gone(50),
    Self = self(),
    Dummy = spawn(fun() ->
        receive
            Msg -> Self ! {dummy_got, Msg}
        end
    end),
    true = register(geo_reconcile, Dummy),
    {ok, Pid} = geo_membership:start_link(),
    unlink(Pid),
    receive
        {dummy_got, Msg} -> ?assertEqual({'$gen_cast', request_sweep}, Msg)
    after 1000 -> error(no_sweep_request)
    end,
    stop(Pid).

format_status_has_no_user_or_room() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    Holder = spawn_worker(?U1, deadline(5000), h),
    {h, ok} = await(h),
    Status = sys:get_status(geo_membership),
    Text = printed(Status),
    ?assertEqual(nomatch, string:find(Text, "chaterl.localhost")),
    ?assertEqual(nomatch, re:run(Text, "r_[a-z2-7]{26}", [{capture, none}])),
    ?assertEqual(nomatch, string:find(Text, "u0123456789")),
    %% terminate-style status: the message and the reason are redacted too
    Redacted = geo_membership:format_status(#{
        state => #{locks => #{?U1 => x}, monitors => #{}},
        message => {settle, ?U1, ?A},
        reason => {badmatch, ?U1, ?A},
        log => [{in, {settle, ?U1, ?A}}]
    }),
    RText = printed(Redacted),
    ?assertEqual(nomatch, string:find(RText, "chaterl.localhost")),
    ?assertEqual(nomatch, re:run(RText, "r_[a-z2-7]{26}", [{capture, none}])),
    ?assertMatch(#{state := #{locks := 1, rows := 1}, log := []}, Redacted),
    done(Holder).

%% A callback that fails exits with a bare atom; the crash report holds no user or room.
crash_reports_hold_no_user_or_room() ->
    {ok, []} = geo_membership:settle(?U1, ?A),
    Pid = whereis(geo_membership),
    Ref = monitor(process, Pid),
    %% not a list: dedupe/1 raises inside the callback
    ?assertEqual({error, unavailable}, geo_membership:requeue(?U1, {not_a_list, ?U1, ?B})),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(membership_failed, Reason)
    after 2000 -> error(not_crashed)
    end,
    timer:sleep(100),
    Text = printed(events()),
    ?assertEqual(nomatch, string:find(Text, "chaterl.localhost")),
    ?assertEqual(nomatch, re:run(Text, "r_[a-z2-7]{26}", [{capture, none}])),
    ?assertEqual(nomatch, string:find(Text, "u0123456789")),
    %% the crash was logged (proves the scan looked at something)
    ?assertNotEqual(nomatch, string:find(Text, "membership_failed")).

%% No owner process: nothing crashes, the callers get the documented answers.
owner_not_running_test() ->
    ?assertEqual({error, unavailable}, geo_membership:adopt(?U1, ?A)),
    ?assertEqual(undefined, whereis(geo_membership)),
    ?assertEqual({error, busy}, geo_membership:acquire(?U1, deadline(5000))),
    ?assertEqual({error, unavailable}, geo_membership:settle(?U1, ?A)),
    ?assertEqual({error, unavailable}, geo_membership:requeue(?U1, [?A])),
    ?assertEqual(ok, geo_membership:release(?U1)),
    ?assertEqual(none, geo_membership:current(?U1)),
    ?assertEqual({error, unavailable}, geo_membership:refresh(?U1, ?A)),
    ?assertEqual({error, unavailable}, geo_membership:forget(?U1, ?A)),
    ?assertEqual({error, unavailable}, geo_membership:prune_pending(?U1, [?A])),
    ?assertEqual(none, geo_membership:entry(?U1)),
    ?assertEqual([], geo_membership:expiry_candidates(0, 10)),
    ?assertEqual([], geo_membership:oldest(5)),
    ?assertEqual(0, geo_membership:size()).

%%% Helpers --------------------------------------------------------------------------------

user(N) ->
    iolist_to_binary(["u", io_lib:format("~32.16.0b", [N]), "@chaterl.localhost"]).

room(N) ->
    Digits = [$a + (C - $0) || C <- integer_to_list(N)],
    Chars = lists:duplicate(26 - length(Digits), $a) ++ Digits,
    iolist_to_binary(["r_", Chars, "@muc.chaterl.localhost"]).

deadline(Ms) -> erlang:monotonic_time(millisecond) + Ms.

%% Acquires; reports {Tag, Result}; if it got the lock it keeps it until told `done`.
spawn_worker(User, Deadline, Tag) ->
    Parent = self(),
    spawn(fun() ->
        Result = geo_membership:acquire(User, Deadline),
        Parent ! {Tag, Result},
        case Result of
            ok ->
                receive
                    done -> geo_membership:release(User)
                end;
            _ ->
                ok
        end
    end).

done(Pid) ->
    Pid ! done,
    ok.

await(Tag) ->
    receive
        {Tag, _} = Msg -> Msg
    after 3000 -> timeout
    end.

poll(Tag) ->
    receive
        {Tag, _} = Msg -> Msg
    after 100 -> none
    end.

events() ->
    [E || {event, E} <- ets:tab2list(?TABLE)].

printed(Term) ->
    lists:flatten(io_lib:format("~0p", [Term])).
