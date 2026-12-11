%% geo_rate with a real owner process. Time-dependent properties use intervals of minutes, so the
%% few milliseconds a test takes cannot change a verdict.
-module(geo_rate_tests).

-include_lib("eunit/include/eunit.hrl").
%% eunit.hrl defines a LET macro too; PropEr's ?LET is the one used below.
-undef(LET).
-include_lib("proper/include/proper.hrl").

%% logger handler callback
-export([log/2]).

-define(USER, <<"u0123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(USER2, <<"u1123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(PEER, {{203, 0, 113, 7}, 51234}).
-define(A, <<"u4pruyd">>).
-define(C, <<"gcpvj0d">>).
-define(TABLE, geo_rate).
-define(HANDLER, geo_rate_test_capture).
-define(LOG, geo_rate_test_log).

cfg() ->
    cfg(#{}).

cfg(Overrides) ->
    maps:merge(
        #{
            buckets => #{
                locate => #{capacity => 10, interval_ms => 60000},
                session => #{capacity => 3, interval_ms => 60000},
                renew => #{capacity => 2, interval_ms => 60000}
            },
            max_speed_mps => 100,
            reset_after_ms => 3600000,
            sweep_interval_ms => 3600000,
            max_rows => 100000,
            trusted_proxies => []
        },
        Overrides
    ).

%%% Pure gcra/3 ------------------------------------------------------------------------------

gcra_capacity_then_deny_test() ->
    B = #{capacity => 3, interval_ms => 1000},
    {allow, T1} = geo_rate:gcra(0, 5000, B),
    {allow, T2} = geo_rate:gcra(T1, 5000, B),
    {allow, T3} = geo_rate:gcra(T2, 5000, B),
    ?assertEqual({allow, 8000}, {allow, T3}),
    ?assertEqual({deny, 1000}, geo_rate:gcra(T3, 5000, B)).

gcra_deny_consumes_nothing_test() ->
    B = #{capacity => 1, interval_ms => 1000},
    {allow, T1} = geo_rate:gcra(0, 5000, B),
    {deny, 1000} = geo_rate:gcra(T1, 5000, B),
    %% the stored value did not change, so the same call denies the same way
    ?assertEqual({deny, 1000}, geo_rate:gcra(T1, 5000, B)),
    ?assertEqual({deny, 1}, geo_rate:gcra(T1, 5999, B)),
    ?assertMatch({allow, _}, geo_rate:gcra(T1, 6000, B)).

gcra_spaced_requests_always_pass_test() ->
    B = #{capacity => 2, interval_ms => 1000},
    Run = fun(Now, Tat) ->
        {allow, New} = geo_rate:gcra(Tat, Now, B),
        New
    end,
    lists:foldl(Run, 0, [1000 * N || N <- lists:seq(1, 50)]),
    ok.

gcra_negative_now_test() ->
    Now = -576460750274,
    B = #{capacity => 2, interval_ms => 100},
    {allow, T1} = geo_rate:gcra(Now - 5000, Now, B),
    {allow, T2} = geo_rate:gcra(T1, Now, B),
    ?assertEqual(Now + 200, T2),
    ?assertEqual({deny, 100}, geo_rate:gcra(T2, Now, B)).

gcra_old_tat_is_an_empty_bucket_test() ->
    B = #{capacity => 5, interval_ms => 1000},
    ?assertEqual({allow, 11000}, geo_rate:gcra(-99999999, 10000, B)).

pseudonym_test() ->
    K = <<"k">>,
    ?assertEqual(16, byte_size(geo_rate:pseudonym(K, <<"u:x">>))),
    ?assertEqual(geo_rate:pseudonym(K, <<"u:x">>), geo_rate:pseudonym(K, <<"u:x">>)),
    ?assertNotEqual(geo_rate:pseudonym(K, <<"u:x">>), geo_rate:pseudonym(K, <<"ip:x">>)),
    ?assertNotEqual(geo_rate:pseudonym(K, <<"u:x">>), geo_rate:pseudonym(<<"k2">>, <<"u:x">>)).

%%% With the owner ----------------------------------------------------------------------------

owner_test_() ->
    {foreach, fun() -> setup(cfg()) end, fun teardown/1, [
        fun locate_capacity_then_429/0,
        fun deny_consumes_nothing/0,
        fun users_are_independent/0,
        fun session_and_renew_are_separate_buckets/0,
        fun ip_buckets_use_the_client_ip/0,
        fun fifty_processes_one_key/0,
        fun check_move_without_previous_is_ok/0,
        fun accepted_move_blocks_a_far_cell/0,
        fun accept_refreshes_the_time/0,
        fun check_move_is_read_only/0,
        fun requests_never_log/0,
        fun missing_cfg_row_fails_open/0,
        fun stats_count_denials/0
    ]}.

locate_capacity_then_429() ->
    [?assertEqual(ok, geo_rate:take_user(locate, ?USER)) || _ <- lists:seq(1, 10)],
    ?assertEqual({limited, 60}, geo_rate:take_user(locate, ?USER)),
    %% still limited, and still the same wait (a denied request consumes nothing)
    ?assertMatch({limited, S} when S >= 59 andalso S =< 60, geo_rate:take_user(locate, ?USER)).

deny_consumes_nothing() ->
    [ok = geo_rate:take_user(locate, ?USER) || _ <- lists:seq(1, 10)],
    [{limited, _} = geo_rate:take_user(locate, ?USER) || _ <- lists:seq(1, 200)],
    {bucket, locate, Key} = bucket_key_of(?USER),
    [{_, Tat}] = ets:lookup(?TABLE, {bucket, locate, Key}),
    Now = erlang:monotonic_time(millisecond),
    %% Tat is at most Now + capacity * interval (+ a little for the clock)
    ?assert(Tat - Now =< 10 * 60000),
    ?assert(Tat - Now > 9 * 60000).

users_are_independent() ->
    [ok = geo_rate:take_user(locate, ?USER) || _ <- lists:seq(1, 10)],
    ?assertMatch({limited, _}, geo_rate:take_user(locate, ?USER)),
    ?assertEqual(ok, geo_rate:take_user(locate, ?USER2)).

session_and_renew_are_separate_buckets() ->
    [?assertEqual(ok, geo_rate:take_ip(session, ?PEER, undefined)) || _ <- lists:seq(1, 3)],
    ?assertEqual({limited, 60}, geo_rate:take_ip(session, ?PEER, undefined)),
    [?assertEqual(ok, geo_rate:take_ip(renew, ?PEER, undefined)) || _ <- lists:seq(1, 2)],
    ?assertEqual({limited, 60}, geo_rate:take_ip(renew, ?PEER, undefined)).

ip_buckets_use_the_client_ip() ->
    %% trusted_proxies is empty in this config: the header is ignored, so one bucket
    [ok = geo_rate:take_ip(session, ?PEER, <<"198.51.100.1">>) || _ <- lists:seq(1, 3)],
    ?assertMatch({limited, _}, geo_rate:take_ip(session, ?PEER, <<"198.51.100.2">>)),
    %% another peer has its own bucket
    ?assertEqual(ok, geo_rate:take_ip(session, {{203, 0, 113, 8}, 1}, undefined)).

fifty_processes_one_key() ->
    Parent = self(),
    Pids = [
        spawn_link(fun() -> Parent ! {self(), geo_rate:take_user(locate, ?USER)} end)
     || _ <- lists:seq(1, 50)
    ],
    Results = [
        receive
            {Pid, R} -> R
        end
     || Pid <- Pids
    ],
    ?assertEqual(10, length([ok || ok <- Results])),
    ?assertEqual(40, length([L || {limited, _} = L <- Results])).

check_move_without_previous_is_ok() ->
    ?assertEqual(ok, geo_rate:check_move(?USER, ?C)).

accepted_move_blocks_a_far_cell() ->
    ok = geo_rate:accept_move(?USER, ?A),
    ?assertMatch(
        {error, {implausible_move, S}} when S >= 3590 andalso S =< 3600,
        geo_rate:check_move(?USER, ?C)
    ),
    %% the neighbouring cell and the same cell are fine, another user is unaffected
    ?assertEqual(ok, geo_rate:check_move(?USER, ?A)),
    ?assertEqual(ok, geo_rate:check_move(?USER, <<"u4pruye">>)),
    ?assertEqual(ok, geo_rate:check_move(?USER2, ?C)).

accept_refreshes_the_time() ->
    ok = geo_rate:accept_move(?USER, ?A),
    {move, Key} = move_key_of(?USER),
    [{_, ?A, T1}] = ets:lookup(?TABLE, {move, Key}),
    timer:sleep(5),
    ok = geo_rate:accept_move(?USER, ?A),
    [{_, ?A, T2}] = ets:lookup(?TABLE, {move, Key}),
    ?assert(T2 > T1),
    ok = geo_rate:accept_move(?USER, <<"u4pruye">>),
    [{_, <<"u4pruye">>, _}] = ets:lookup(?TABLE, {move, Key}).

check_move_is_read_only() ->
    Before = lists:sort(ets:tab2list(?TABLE)),
    ok = geo_rate:check_move(?USER, ?C),
    ?assertEqual(Before, lists:sort(ets:tab2list(?TABLE))),
    ok = geo_rate:accept_move(?USER, ?A),
    Mid = lists:sort(ets:tab2list(?TABLE)),
    {error, _} = geo_rate:check_move(?USER, ?C),
    %% a rejection bumps the jump counter and nothing else
    Diff = lists:sort(ets:tab2list(?TABLE)) -- Mid,
    ?assertEqual([{{stat, jump}, 1}], Diff).

requests_never_log() ->
    [geo_rate:take_user(locate, ?USER) || _ <- lists:seq(1, 15)],
    [geo_rate:take_ip(session, ?PEER, <<"198.51.100.1">>) || _ <- lists:seq(1, 5)],
    ok = geo_rate:accept_move(?USER, ?A),
    {error, _} = geo_rate:check_move(?USER, ?C),
    timer:sleep(50),
    ?assertEqual([], events()).

missing_cfg_row_fails_open() ->
    true = ets:delete(?TABLE, '$cfg'),
    ?assertEqual(ok, geo_rate:take_user(locate, ?USER)),
    ?assertEqual(ok, geo_rate:take_ip(session, ?PEER, undefined)),
    ?assertEqual(ok, geo_rate:check_move(?USER, ?C)),
    ?assertEqual(ok, geo_rate:accept_move(?USER, ?A)).

stats_count_denials() ->
    [geo_rate:take_user(locate, ?USER) || _ <- lists:seq(1, 13)],
    [geo_rate:take_ip(session, ?PEER, undefined) || _ <- lists:seq(1, 5)],
    ?assertEqual(3, stat(locate)),
    ?assertEqual(2, stat(session)),
    ?assertEqual(0, stat(renew)).

%%% Sweep, cap, summary ------------------------------------------------------------------------

sweep_test_() ->
    {foreach, fun() -> setup(cfg()) end, fun teardown/1, [
        fun sweep_deletes_expired_keeps_live/0,
        fun sweep_rearms_one_timer/0,
        fun summary_logged_once_with_counts/0,
        fun no_summary_when_idle/0
    ]}.

sweep_deletes_expired_keeps_live() ->
    Now = erlang:monotonic_time(millisecond),
    Reset = 3600000,
    ets:insert(?TABLE, [
        {{bucket, locate, <<"expired">>}, Now - 1},
        {{bucket, locate, <<"at-rest">>}, Now},
        {{bucket, session, <<"live">>}, Now + 100000},
        {{move, <<"old">>}, ?A, Now - Reset - 1},
        {{move, <<"fresh">>}, ?A, Now - Reset + 60000},
        {{move, <<"new">>}, ?A, Now}
    ]),
    sweep(),
    ?assertEqual([], ets:lookup(?TABLE, {bucket, locate, <<"expired">>})),
    ?assertEqual([], ets:lookup(?TABLE, {bucket, locate, <<"at-rest">>})),
    ?assertMatch([_], ets:lookup(?TABLE, {bucket, session, <<"live">>})),
    ?assertEqual([], ets:lookup(?TABLE, {move, <<"old">>})),
    ?assertMatch([_], ets:lookup(?TABLE, {move, <<"fresh">>})),
    ?assertMatch([_], ets:lookup(?TABLE, {move, <<"new">>})),
    %% the config row and the counters are never swept
    ?assertMatch([_], ets:lookup(?TABLE, '$cfg')),
    ?assertEqual(0, stat(locate)).

sweep_rearms_one_timer() ->
    Pid = whereis(geo_rate),
    %% a manual sweep cancels the pending timer before arming the next: no second chain
    #{timer := Old} = sys:get_state(Pid),
    ?assertNotEqual(false, erlang:read_timer(Old)),
    sweep(),
    ?assertEqual(false, erlang:read_timer(Old)),
    ?assertEqual(1, length(pending_timers(Pid))).

summary_logged_once_with_counts() ->
    [geo_rate:take_user(locate, ?USER) || _ <- lists:seq(1, 12)],
    ok = geo_rate:accept_move(?USER, ?A),
    {error, _} = geo_rate:check_move(?USER, ?C),
    {error, _} = geo_rate:check_move(?USER, ?C),
    sweep(),
    [#{event := rate_summary} = Summary] = events(),
    ?assertMatch(
        #{locate := 2, places := 0, report := 0, session := 0, renew := 0, jump := 2, rows := _},
        Summary
    ),
    ?assert(lists:all(fun is_integer/1, [V || {K, V} <- maps:to_list(Summary), K =/= event])),
    %% the counters were drained: the next sweep says nothing
    sweep(),
    ?assertEqual(1, length(events())).

no_summary_when_idle() ->
    sweep(),
    sweep(),
    ?assertEqual([], events()).

cap_test_() ->
    {foreach, fun() -> setup(cfg(#{max_rows => 8})) end, fun teardown/1, [
        fun cap_allows_and_does_not_track_new_keys/0,
        fun cap_warning_once_per_sweep/0
    ]}.

%% 5 base rows (config + 4 counters) plus 3 buckets fill the table.
fill() ->
    [
        ok = geo_rate:take_user(locate, <<"filler", (integer_to_binary(N))/binary>>)
     || N <- [1, 2, 3]
    ],
    8 = ets:info(?TABLE, size),
    ok.

cap_allows_and_does_not_track_new_keys() ->
    ok = fill(),
    [?assertEqual(ok, geo_rate:take_user(locate, ?USER)) || _ <- lists:seq(1, 30)],
    ?assertEqual(8, ets:info(?TABLE, size)),
    ok = geo_rate:accept_move(?USER, ?A),
    ?assertEqual(8, ets:info(?TABLE, size)),
    ?assertEqual(ok, geo_rate:check_move(?USER, ?C)),
    %% a key that is already tracked keeps being limited
    [ok = geo_rate:take_user(locate, <<"filler1">>) || _ <- lists:seq(1, 9)],
    ?assertMatch({limited, _}, geo_rate:take_user(locate, <<"filler1">>)).

cap_warning_once_per_sweep() ->
    ok = fill(),
    sweep(),
    sweep(),
    Warnings = [E || #{event := rate_table_full} = E <- events()],
    ?assertEqual(2, length(Warnings)),
    ?assertMatch([#{rows := 8}, #{rows := 8}], Warnings),
    %% once the rows expire the warning stops
    Now = erlang:monotonic_time(millisecond),
    ets:insert(?TABLE, [
        {K, Now - 1}
     || {bucket, _, _} = K <- [K0 || {K0, _} <- ets:tab2list(?TABLE), is_tuple(K0)]
    ]),
    sweep(),
    ?assertEqual(2, length([E || #{event := rate_table_full} = E <- events()])).

%%% Property: the table agrees with the pure bucket -------------------------------------------

take_sequence_property_test_() ->
    {timeout, 120, fun() ->
        setup(cfg()),
        try
            ?assert(
                proper:quickcheck(prop_take_matches_gcra(), [
                    {numtests, 200}, {to_file, user}
                ]) =:= true
            )
        after
            teardown(ok)
        end
    end}.

prop_take_matches_gcra() ->
    ?FORALL(
        {Capacity, Seconds, N},
        {proper_types:integer(1, 20), proper_types:integer(100, 600), proper_types:integer(1, 40)},
        begin
            %% a fresh key per run, a bucket of Capacity tokens, one token per Seconds
            ets:insert(?TABLE, {'$cfg', set_bucket(Capacity, Seconds * 1000)}),
            Key = <<"prop-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
            Actual = [geo_rate:take_user(locate, Key) || _ <- lists:seq(1, N)],
            Bucket = #{capacity => Capacity, interval_ms => Seconds * 1000},
            Expected = pure_sequence(Bucket, N),
            lists:all(
                fun
                    ({ok, allow}) -> true;
                    ({{limited, S}, {deny, Wait}}) -> abs(S - Wait div 1000) =< 1;
                    (_) -> false
                end,
                lists:zip(Actual, Expected)
            )
        end
    ).

set_bucket(Capacity, IntervalMs) ->
    [{'$cfg', Cfg}] = ets:lookup(?TABLE, '$cfg'),
    Cfg#{buckets => #{locate => #{capacity => Capacity, interval_ms => IntervalMs}}}.

%% N takes at one instant against the pure function.
pure_sequence(Bucket, N) ->
    Now = 0,
    {Out, _} = lists:mapfoldl(
        fun(_, Tat) ->
            case geo_rate:gcra(Tat, Now, Bucket) of
                {allow, New} -> {allow, New};
                {deny, _} = Deny -> {Deny, Tat}
            end
        end,
        Now - 1,
        lists:seq(1, N)
    ),
    Out.

%%% No owner ---------------------------------------------------------------------------------

no_owner_everything_is_allowed_test() ->
    ?assertEqual(undefined, whereis(geo_rate)),
    ?assertEqual(undefined, ets:whereis(?TABLE)),
    [?assertEqual(ok, geo_rate:take_user(locate, ?USER)) || _ <- lists:seq(1, 50)],
    [?assertEqual(ok, geo_rate:take_ip(session, ?PEER, <<"1.2.3.4">>)) || _ <- lists:seq(1, 50)],
    ?assertEqual(ok, geo_rate:accept_move(?USER, ?A)),
    ?assertEqual(ok, geo_rate:check_move(?USER, ?C)).

odd_arguments_fail_open_test_() ->
    {setup, fun() -> setup(cfg()) end, fun teardown/1, [
        ?_assertEqual(ok, geo_rate:take_user(locate, not_a_binary)),
        ?_assertEqual(ok, geo_rate:take_user(nope, ?USER)),
        ?_assertEqual(ok, geo_rate:take_ip(session, garbage, garbage)),
        ?_assertEqual(ok, geo_rate:take_ip(other, ?PEER, undefined)),
        ?_assertEqual(ok, geo_rate:check_move(not_a_binary, ?A)),
        ?_assertEqual(ok, geo_rate:accept_move(not_a_binary, ?A))
    ]}.

%%% Privacy ------------------------------------------------------------------------------------

privacy_test_() ->
    {foreach, fun() -> setup(cfg()) end, fun teardown/1, [
        fun table_rows_hold_no_raw_ip_or_jid/0,
        fun keys_are_pseudonyms_under_the_boot_key/0,
        fun sys_get_status_holds_counts_only/0,
        fun format_status_redacts_everything/0,
        fun forced_crash_exits_with_a_bare_atom_and_logs_no_data/0
    ]}.

traffic() ->
    ok = geo_rate:take_user(locate, ?USER),
    ok = geo_rate:take_ip(session, ?PEER, <<"198.51.100.1">>),
    ok = geo_rate:take_ip(renew, ?PEER, undefined),
    ok = geo_rate:accept_move(?USER, ?A),
    {error, _} = geo_rate:check_move(?USER, ?C).

table_rows_hold_no_raw_ip_or_jid() ->
    traffic(),
    Bin = term_to_binary(ets:tab2list(?TABLE)),
    ?assertEqual(nomatch, binary:match(Bin, ?USER)),
    ?assertEqual(nomatch, binary:match(Bin, <<"u0123456789">>)),
    ?assertEqual(nomatch, binary:match(Bin, <<"chaterl.localhost">>)),
    ?assertEqual(nomatch, binary:match(Bin, <<4, 203, 0, 113, 7>>)),
    ?assertEqual(nomatch, binary:match(Bin, <<4, 198, 51, 100, 1>>)),
    ?assertEqual(nomatch, binary:match(Bin, <<"203.0.113">>)),
    ?assertEqual(nomatch, binary:match(Bin, <<"198.51.100">>)),
    ?assertEqual(nomatch, binary:match(Bin, <<"unknown">>)).

keys_are_pseudonyms_under_the_boot_key() ->
    traffic(),
    [{'$cfg', #{hmac_key := Hk}}] = ets:lookup(?TABLE, '$cfg'),
    ?assertEqual(32, byte_size(Hk)),
    UserKey = geo_rate:pseudonym(Hk, <<"u:", ?USER/binary>>),
    ?assertMatch([_], ets:lookup(?TABLE, {bucket, locate, UserKey})),
    ?assertMatch([{_, ?A, _}], ets:lookup(?TABLE, {move, UserKey})),
    IpKey = geo_rate:pseudonym(Hk, <<"ip:", (geo_client_ip:bucket_key({203, 0, 113, 7}))/binary>>),
    ?assertMatch([_], ets:lookup(?TABLE, {bucket, session, IpKey})),
    %% a restart draws a new key
    ok = gen_server:stop(geo_rate),
    {ok, Pid} = geo_rate:start_link(cfg()),
    unlink(Pid),
    [{'$cfg', #{hmac_key := Hk2}}] = ets:lookup(?TABLE, '$cfg'),
    ?assertNotEqual(Hk, Hk2).

sys_get_status_holds_counts_only() ->
    traffic(),
    Text = printed(sys:get_status(geo_rate)),
    assert_no_data(Text),
    ?assertMatch({match, _}, re:run(Text, "rows")).

format_status_redacts_everything() ->
    Status = geo_rate:format_status(#{
        state => #{sweep_ms => 1, timer => make_ref()},
        message => {x, ?USER, ?PEER, ?A},
        reason => {badmatch, ?USER, ?PEER},
        log => [{in, ?USER}]
    }),
    ?assertMatch(
        #{state := #{rows := N}, message := redacted, reason := redacted, log := []} when
            is_integer(N),
        Status
    ),
    assert_no_data(printed(Status)).

forced_crash_exits_with_a_bare_atom_and_logs_no_data() ->
    traffic(),
    Pid = whereis(geo_rate),
    Ref = monitor(process, Pid),
    %% without the config row the sweep callback fails
    true = ets:delete(?TABLE, '$cfg'),
    Pid ! sweep,
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(rate_failed, Reason)
    after 2000 -> error(not_crashed)
    end,
    timer:sleep(100),
    Text = printed(events()),
    assert_no_data(Text),
    %% the crash was logged (proves the scan looked at something)
    ?assertNotEqual(nomatch, string:find(Text, "rate_failed")).

assert_no_data(Text) ->
    ?assertEqual(nomatch, string:find(Text, "chaterl.localhost")),
    ?assertEqual(nomatch, string:find(Text, "u0123456789")),
    ?assertEqual(nomatch, string:find(Text, "203.0.113")),
    ?assertEqual(nomatch, string:find(Text, "198.51.100")),
    ?assertEqual(nomatch, string:find(Text, "51234")),
    ?assertEqual(nomatch, string:find(Text, "u4pruyd")),
    ?assertEqual(nomatch, string:find(Text, "gcpvj0d")),
    ?assertEqual(nomatch, string:find(Text, "hmac_key")).

%%% Supervision shape --------------------------------------------------------------------------

%% geo_service_sup lists the children in this order (the table must exist before the first request
%% and before the membership table's users).
child_order_test() ->
    {ok, {_, Specs}} = geo_service_sup:init(sup_args()),
    Ids = [Id || #{id := Id} <- Specs],
    ?assertMatch(
        [
            geo_mongo_sup,
            geo_rate,
            geo_membership,
            geo_reconcile,
            geo_account_cleanup,
            geo_room_janitor,
            _Http
        ],
        Ids
    ),
    [Rate] = [S || #{id := geo_rate} = S <- Specs],
    ?assertMatch(#{restart := permanent, shutdown := 5000, type := worker}, Rate).

sup_args() ->
    #{
        listen => #{ip => {127, 0, 0, 1}, port => 0},
        mongo => #{
            seed => {single, "127.0.0.1:27018"},
            database => <<"x">>,
            auth => none,
            tls => false,
            pool_size => 1
        },
        session => #{
            jwt_secret => <<"jwt-key-0123456789-abcdefghijklmnopqrs">>,
            room_name_key => <<"room-key-0123456789-abcdefghijklmnop">>,
            xmpp_domain => <<"chaterl.localhost">>,
            muc_domain => <<"muc.chaterl.localhost">>,
            room_owner => <<"nearby-rooms">>,
            admin => #{
                url => "http://127.0.0.1:1/api/graphql",
                authorization => <<"Basic x">>,
                basic_b64 => <<"x">>,
                password => <<"adm1n-pw">>
            }
        },
        reconcile => #{
            start_delay_ms => 1000,
            sweep_interval_ms => 900000,
            expiry_ms => 1800000,
            expiry_tick_ms => 60000,
            max_rows => 100000
        },
        rate => cfg(),
        cleanup_delays_ms => [30000, 90000],
        room_janitor => #{idle_ms => 86400000, interval_ms => 600000}
    }.

%%% Helpers ----------------------------------------------------------------------------------

setup(Cfg) ->
    ?LOG = ets:new(?LOG, [named_table, public, ordered_set]),
    ok = logger:add_handler(?HANDLER, ?MODULE, #{level => all}),
    {ok, Pid} = geo_rate:start_link(Cfg),
    unlink(Pid),
    ok.

teardown(_) ->
    _ = logger:remove_handler(?HANDLER),
    case whereis(geo_rate) of
        undefined -> ok;
        Pid -> catch gen_server:stop(Pid)
    end,
    catch ets:delete(?LOG),
    ok.

log(#{msg := {report, #{event := _} = Report}}, _Config) ->
    true = ets:insert(?LOG, {erlang:unique_integer([monotonic]), Report}),
    ok;
log(#{msg := Msg}, _Config) ->
    true = ets:insert(?LOG, {erlang:unique_integer([monotonic]), Msg}),
    ok.

%% Everything the owner and the request functions logged (log level all, geo_rate only).
events() ->
    [E || {_, E} <- ets:tab2list(?LOG)].

printed(Term) ->
    lists:flatten(io_lib:format("~0p", [Term])).

%% Run a sweep now and wait until it is done.
sweep() ->
    whereis(geo_rate) ! sweep,
    _ = sys:get_state(geo_rate),
    ok.

stat(Kind) ->
    case ets:lookup(?TABLE, {stat, Kind}) of
        [{_, N}] -> N;
        [] -> 0
    end.

bucket_key_of(Jid) ->
    [{'$cfg', #{hmac_key := Hk}}] = ets:lookup(?TABLE, '$cfg'),
    {bucket, locate, geo_rate:pseudonym(Hk, <<"u:", Jid/binary>>)}.

move_key_of(Jid) ->
    {bucket, locate, Key} = bucket_key_of(Jid),
    {move, Key}.

%% The state's timer reference, if it is still pending.
pending_timers(Pid) ->
    #{timer := Ref} = sys:get_state(Pid),
    case erlang:read_timer(Ref) of
        false -> [];
        _ -> [Ref]
    end.
