%% POST /api/locate end to end: the real application, a real MongoDB (database chaterl_ct only)
%% and the fake MongooseIM admin API (only for a valid admin URL). The suite is skipped, loudly,
%% when Mongo is not reachable at GEO_CT_MONGO_HOSTS (default 127.0.0.1:27018).
%%
%% Privacy is the point: the crash_injection group makes the handler crash after the body is
%% decoded (meck) and proves that no log event carries a coordinate; the last case scans every
%% event captured during the suite.
-module(geo_locate_SUITE).

-include_lib("common_test/include/ct.hrl").

-export([
    all/0,
    groups/0,
    init_per_suite/1,
    end_per_suite/1,
    init_per_group/2,
    end_per_group/2,
    init_per_testcase/2,
    end_per_testcase/2
]).
-export([
    places_in_cell/1,
    places_rejects/1,
    places_bucket_429/1,
    places_mongo_down_503/1,
    report_saved_once/1,
    report_rejects/1,
    report_bucket_429/1,
    report_mongo_down_503/1
]).
-export([
    janitor_retires_idle_empty_room/1,
    janitor_keeps_occupied_room/1,
    janitor_loads_unloaded_room_to_delete_it/1,
    janitor_skips_fresh_rooms/1,
    janitor_delete_failure_restores_the_document/1,
    revoke_after_retire_never_recreates/1,
    locate_after_retire_recreates/1
]).
-export([
    locate_200_block/1,
    same_cell_updates/1,
    ranges/1,
    edges/1,
    auth_401_matrix/1,
    method_405/1,
    validation/1,
    bad_charset_415/1,
    mongo_unavailable_503/1,
    grants_membership/1,
    opaque_room_names/1,
    same_cell_one_set_member/1,
    admin_unavailable_503/1,
    admin_unauthorized_500/1,
    configure_mismatch_500/1,
    slow_room_503/1,
    non_pseudonymous_sub_401/1,
    crash_in_cell_for/1,
    crash_function_clause_with_args/1,
    crash_case_clause_after_store/1,
    crash_in_room_access/1,
    move_revokes_old/1,
    same_cell_no_revoke/1,
    back_and_forth/1,
    revoke_failure_still_200/1,
    revoke_unloaded_room/1,
    concurrent_same_user/1,
    lock_timeout_503/1,
    slow_user_503_releases_lock/1,
    slow_user_does_not_block_others/1,
    owner_restart_forgets/1,
    reconcile_revokes_absent_after_restart/1,
    reconcile_adopts_present_then_move_revokes/1,
    reconcile_unknown_memberships/1,
    reconcile_tracked_stale_room/1,
    reconcile_skips_unloaded/1,
    reconcile_on_load/1,
    reconcile_races_live_locate/1,
    reconcile_list_users_fail_safe/1,
    reconcile_mim_down_at_boot/1,
    reconcile_owner_restart_sweeps/1,
    expiry_revokes_non_occupant/1,
    expiry_keeps_occupant/1,
    expiry_after_occupant_leaves/1,
    expiry_vs_live_move/1,
    expiry_unloaded_room_forgets_without_load/1,
    expiry_mim_down_backoff/1,
    expiry_logs_clean/1,
    periodic_sweep_revokes_iq_restored/1,
    locate_bucket_429/1,
    rate_charges_only_the_right_requests/1,
    jump_far_is_409_and_touches_nothing/1,
    jump_near_is_fine_and_far_waits_for_speed/1,
    jump_authoritative_check_under_the_lock/1,
    failed_grants_leave_no_move_state/1,
    geo_rate_restart_fails_open/1,
    rate_state_and_logs_hold_no_identity/1,
    logs_contain_no_coordinates/1
]).
%% logger handler callback
-export([log/2]).

-define(DB, "chaterl_ct").
-define(JWT_SECRET, "ct-jwt-secret-0123456789-abcdefghijklmnop").
-define(ADMIN_USER, "admin").
-define(ADMIN_PASSWORD, "ct-admin-password").
-define(DOMAIN, "chaterl.localhost").
%% The cell room of the A/B sentinels.
-define(ROOM_A, <<"r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost">>).
-define(HANDLER, geo_locate_ct_capture).
-define(BODY_200,
    <<"{\"cell\":\"u4pruyd\",\"precision\":7,\"range\":\"block\",\"room_jid\":\"r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost\"}">>
).
-define(BODY_401,
    <<"{\"error\":\"unauthorized\",\"message\":\"A valid bearer token is required.\"}">>
).
-define(REALM, <<"Bearer realm=\"chaterl-api\"">>).
-define(INVALID, <<"Bearer realm=\"chaterl-api\", error=\"invalid_token\"">>).
%% Sentinels (never real positions). A and B are both in u4pruyd.
-define(A_LAT, "57.6491137").
-define(A_LNG, "10.4074419").
-define(B_LAT, "57.6485531").
-define(B_LNG, "10.4070917").
%% C and D are in the next two cells east of A's (u4pruye, u4pruys), for the moves: the jump check
%% (ADR-026) is always on, and the cases that move ONE identity between rooms must stay within what
%% the speed limit allows at once (81.7 m and 163.4 m centre to centre, inside the 215.95 m
%% allowance). FAR is London (gcpvj0d, 960 978 m from A), for the cases about the jump check itself;
%% N is about 2.3 km north of A (u4r2hf6, 2 290.55 m).
-define(C_LAT, "57.6483217").
-define(C_LNG, "10.4090124").
-define(D_LAT, "57.6483217").
-define(D_LNG, "10.4103857").
-define(FAR_LAT, "51.5073395").
-define(FAR_LNG, "-0.1284027").
-define(N_LAT, "57.6687").
-define(N_LNG, "10.4075").
-define(SENTINELS, [
    ?A_LAT,
    ?A_LNG,
    ?B_LAT,
    ?B_LNG,
    ?C_LAT,
    ?C_LNG,
    ?D_LAT,
    ?D_LNG,
    ?FAR_LAT,
    ?FAR_LNG,
    ?N_LAT,
    ?N_LNG,
    "90.0000173",
    "180.0000419",
    "57.6491999"
]).
-define(BODY_A, <<"{\"lat\":", ?A_LAT, ",\"lng\":", ?A_LNG, "}">>).
-define(BODY_B, <<"{\"lat\":", ?B_LAT, ",\"lng\":", ?B_LNG, "}">>).
-define(BODY_C, <<"{\"lat\":", ?C_LAT, ",\"lng\":", ?C_LNG, "}">>).
-define(BODY_D, <<"{\"lat\":", ?D_LAT, ",\"lng\":", ?D_LNG, "}">>).
-define(BODY_FAR, <<"{\"lat\":", ?FAR_LAT, ",\"lng\":", ?FAR_LNG, "}">>).
-define(BODY_N, <<"{\"lat\":", ?N_LAT, ",\"lng\":", ?N_LNG, "}">>).

all() ->
    [
        locate_200_block,
        same_cell_updates,
        ranges,
        edges,
        auth_401_matrix,
        method_405,
        validation,
        bad_charset_415,
        grants_membership,
        opaque_room_names,
        same_cell_one_set_member,
        admin_unavailable_503,
        admin_unauthorized_500,
        configure_mismatch_500,
        slow_room_503,
        non_pseudonymous_sub_401,
        move_revokes_old,
        same_cell_no_revoke,
        back_and_forth,
        revoke_failure_still_200,
        revoke_unloaded_room,
        concurrent_same_user,
        lock_timeout_503,
        slow_user_503_releases_lock,
        slow_user_does_not_block_others,
        owner_restart_forgets,
        places_in_cell,
        places_rejects,
        report_saved_once,
        report_rejects,
        {group, reconcile},
        {group, expiry},
        {group, periodic},
        {group, rate},
        {group, mongo_down},
        {group, crash_injection},
        {group, janitor},
        logs_contain_no_coordinates
    ].

groups() ->
    [
        {mongo_down, [], [mongo_unavailable_503, places_mongo_down_503, report_mongo_down_503]},
        {rate, [], [places_bucket_429, report_bucket_429 | rate_cases()]},
        {reconcile, [], [
            reconcile_revokes_absent_after_restart,
            reconcile_adopts_present_then_move_revokes,
            reconcile_unknown_memberships,
            reconcile_tracked_stale_room,
            reconcile_skips_unloaded,
            reconcile_on_load,
            reconcile_races_live_locate,
            reconcile_list_users_fail_safe,
            reconcile_mim_down_at_boot,
            reconcile_owner_restart_sweeps
        ]},
        {expiry, [], expiry_cases()},
        {periodic, [], [periodic_sweep_revokes_iq_restored]},
        {janitor, [], [
            janitor_retires_idle_empty_room,
            janitor_keeps_occupied_room,
            janitor_loads_unloaded_room_to_delete_it,
            janitor_skips_fresh_rooms,
            janitor_delete_failure_restores_the_document,
            revoke_after_retire_never_recreates,
            locate_after_retire_recreates
        ]},
        {crash_injection, [], [
            crash_in_cell_for,
            crash_function_clause_with_args,
            crash_case_clause_after_store,
            crash_in_room_access
        ]}
    ].

init_per_suite(Config) ->
    Hosts = hosts(),
    case reachable(Hosts) of
        false ->
            {skip, "MongoDB not reachable at " ++ Hosts ++ " (set GEO_CT_MONGO_HOSTS)"};
        true ->
            {ok, _} = application:ensure_all_started(inets),
            {ok, FakePort} = geo_fake_mim:start(),
            start_app(Hosts, FakePort),
            wait_ready(10000),
            {true, _} = run_command(#{<<"dropDatabase">> => 1}),
            %% The rooms indexes, as in infra/mongo/init-indexes.js (geo_mongo_SUITE has the
            %% drift guard for that file).
            {true, #{<<"ok">> := Ok}} = run_command(#{
                <<"createIndexes">> => <<"rooms">>,
                <<"indexes">> => [
                    #{
                        <<"key">> => #{<<"lastActiveAt">> => 1},
                        <<"name">> => <<"lastActiveAt_ttl">>,
                        <<"expireAfterSeconds">> => 7 * 24 * 3600
                    }
                ]
            }),
            true = (Ok == 1),
            %% Debug for the whole suite: the driver is chatty, so assertions filter by event.
            Level = maps:get(level, logger:get_primary_config()),
            ok = logger:set_primary_config(level, debug),
            ok = logger:add_handler(?HANDLER, ?MODULE, #{}),
            [{fake_port, FakePort}, {old_level, Level} | Config]
    end.

end_per_suite(Config) ->
    _ = logger:remove_handler(?HANDLER),
    case ?config(old_level, Config) of
        undefined -> ok;
        Level -> logger:set_primary_config(level, Level)
    end,
    _ = run_command(#{<<"dropDatabase">> => 1}),
    application:stop(geo_service),
    geo_fake_mim:stop(),
    ok.

init_per_group(rate, Config) ->
    %% locate bucket {3, 1 s}, speed 100 m/s, reset 60 s (ADR-026)
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config), 3600000, [
        {rate_locate, {3, 1000}},
        {rate_places, {2, 60000}},
        {rate_report, {2, 60000}},
        {jump_max_speed_mps, 100},
        {jump_reset_after_ms, 60000}
    ]),
    wait_ready(15000),
    Config;
init_per_group(expiry, Config) ->
    %% window 1.5 s, tick 0.2 s (ADR-027); sweep and start delay stay long
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config), 3600000, [
        {membership_expiry_ms, 1500}, {membership_expiry_tick_ms, 200}
    ]),
    wait_ready(15000),
    Config;
init_per_group(periodic, Config) ->
    %% first sweep after 100 ms, then one every 500 ms; expiry stays out of the way
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config), 100, [{reconcile_sweep_interval_ms, 500}]),
    wait_ready(15000),
    Config;
init_per_group(mongo_down, Config) ->
    application:stop(geo_service),
    start_app("127.0.0.1:1", ?config(fake_port, Config)),
    Config;
init_per_group(_Group, Config) ->
    Config.

end_per_group(rate, Config) ->
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config)),
    wait_ready(15000),
    ok;
end_per_group(mongo_down, Config) ->
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config)),
    wait_ready(15000),
    ok;
end_per_group(Group, Config) when Group =:= reconcile; Group =:= expiry; Group =:= periodic ->
    %% some cases restarted the application with a short start delay or short expiry timings
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config)),
    wait_ready(15000),
    ok;
end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(Case, Config) ->
    IsReconcile = lists:member(
        Case, reconcile_cases() ++ expiry_cases() ++ [periodic_sweep_revokes_iq_restored]
    ),
    ok = ensure_reconciler(IsReconcile),
    %% every rate case starts with empty buckets and no last cell
    case lists:member(Case, rate_cases()) of
        true -> ok = reset_rate();
        false -> ok
    end,
    delete_all_rooms(),
    ok = geo_fake_mim:set_mode(ok),
    ok = geo_fake_mim:reset(),
    case IsReconcile of
        true -> ok = geo_fake_mim:clear_state();
        false -> ok
    end,
    [{log_mark, length(geo_fake_mim:log_events())} | Config].

%% meck is node-global: always unload, whatever the case did.
end_per_testcase(_Case, _Config) ->
    catch meck:unload(),
    geo_fake_mim:set_mode(ok),
    delete_all_rooms(),
    ok.

%%% Cases --------------------------------------------------------------------------------

locate_200_block(_Config) ->
    {200, Headers, Body} = locate(?BODY_A),
    ?BODY_200 = Body,
    <<"application/json">> = maps:get(<<"content-type">>, Headers),
    <<"no-store">> = maps:get(<<"cache-control">>, Headers),
    <<"nosniff">> = maps:get(<<"x-content-type-options">>, Headers),
    {ok, Doc} = geo_mongo:find_one(
        <<"rooms">>, #{<<"_id">> => <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>}, #{}
    ),
    %% Exactly four keys: no geohash, no centre, no coordinates (ADR-023).
    [<<"_id">>, <<"createdAt">>, <<"lastActiveAt">>, <<"precision">>] =
        lists:sort(maps:keys(Doc)),
    7 = maps:get(<<"precision">>, Doc),
    nomatch = string:find(printed(Doc), ?A_LAT),
    nomatch = string:find(printed(Doc), ?A_LNG),
    Created = maps:get(<<"createdAt">>, Doc),
    Created = maps:get(<<"lastActiveAt">>, Doc).

same_cell_updates(_Config) ->
    {200, _, First} = locate(?BODY_A),
    {ok, Doc1} = geo_mongo:find_one(
        <<"rooms">>, #{<<"_id">> => <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>}, #{}
    ),
    timer:sleep(20),
    {200, _, Second} = locate(?BODY_B),
    %% Created and updated are indistinguishable from the outside.
    First = Second,
    ?BODY_200 = Second,
    1 = count_rooms(),
    {ok, Doc2} = geo_mongo:find_one(
        <<"rooms">>, #{<<"_id">> => <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>}, #{}
    ),
    Created1 = maps:get(<<"createdAt">>, Doc1),
    Created1 = maps:get(<<"createdAt">>, Doc2),
    true = maps:get(<<"lastActiveAt">>, Doc2) > maps:get(<<"lastActiveAt">>, Doc1),
    [<<"_id">>, <<"createdAt">>, <<"lastActiveAt">>, <<"precision">>] =
        lists:sort(maps:keys(Doc2)).

ranges(_Config) ->
    {200, _, Neighbourhood} = locate(body_with(<<"\"range\":\"neighbourhood\"">>)),
    #{<<"cell">> := <<"u4pruy">>, <<"precision">> := 6, <<"room_jid">> := Jid6} =
        json:decode(Neighbourhood),
    <<"r_onaamr6ecnpwtuts625b2ua4c7@muc.chaterl.localhost">> = Jid6,
    Jid6 = geo_test_rooms:jid(<<"u4pruy">>),
    {200, _, Area} = locate(body_with(<<"\"range\":\"area\"">>)),
    #{<<"cell">> := <<"u4pru">>, <<"precision">> := 5, <<"room_jid">> := Jid5} = json:decode(Area),
    <<"r_45xdkaaa6qptueekayrrugkwqy@muc.chaterl.localhost">> = Jid5,
    {ok, D6} = geo_mongo:find_one(
        <<"rooms">>, #{<<"_id">> => geo_test_rooms:id(<<"u4pruy">>)}, #{}
    ),
    6 = maps:get(<<"precision">>, D6),
    {ok, D5} = geo_mongo:find_one(<<"rooms">>, #{<<"_id">> => geo_test_rooms:id(<<"u4pru">>)}, #{}),
    5 = maps:get(<<"precision">>, D5),
    {200, _, Default} = locate(?BODY_A),
    {200, _, Block} = locate(body_with(<<"\"range\":\"block\"">>)),
    Default = Block,
    ?BODY_200 = Block,
    {200, _, WithAccuracy} = locate(body_with(<<"\"range\":\"block\",\"accuracy\":25">>)),
    Block = WithAccuracy,
    %% accuracy alone, and never stored.
    {200, _, Alone} = locate(body_with(<<"\"accuracy\":25.5">>)),
    Block = Alone,
    {ok, Doc} = geo_mongo:find_one(
        <<"rooms">>, #{<<"_id">> => <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>}, #{}
    ),
    [<<"_id">>, <<"createdAt">>, <<"lastActiveAt">>, <<"precision">>] =
        lists:sort(maps:keys(Doc)).

edges(_Config) ->
    Cases = [
        {<<"{\"lat\":90,\"lng\":180}">>, <<"zzzzzzz">>},
        {<<"{\"lat\":-90,\"lng\":-180}">>, <<"0000000">>},
        {<<"{\"lat\":0,\"lng\":180}">>, <<"xbpbpbp">>},
        {<<"{\"lat\":0,\"lng\":-180}">>, <<"8000000">>},
        {<<"{\"lat\":0,\"lng\":0}">>, <<"s000000">>}
    ],
    lists:foreach(
        fun({Body, Hash}) ->
            {200, _, Reply} = locate(Body),
            #{<<"cell">> := Hash, <<"precision">> := 7} = json:decode(Reply)
        end,
        Cases
    ),
    %% One room per cell: lng 180 and -180 are different cells.
    5 = count_rooms().

auth_401_matrix(_Config) ->
    Now = erlang:system_time(second),
    Sub = new_sub(),
    {Good, _} = geo_auth:issue(Sub, <<?JWT_SECRET>>, Now),
    {Expired, _} = geo_auth:issue(Sub, <<?JWT_SECRET>>, Now - 3700),
    {Other, _} = geo_auth:issue(Sub, <<"another-secret-0123456789-abcdefghijkl">>, Now),
    [H, P, S] = binary:split(Good, <<".">>, [global]),
    Claims = json:decode(base64:decode(P, #{mode => urlsafe, padding => false})),
    Forged = b64(iolist_to_binary(json:encode(Claims#{<<"sub">> => new_sub()}))),
    Tampered = <<H/binary, ".", Forged/binary, ".", S/binary>>,
    AlgNone = <<(b64(<<"{\"alg\":\"none\",\"typ\":\"JWT\"}">>))/binary, ".", P/binary, ".">>,
    Json = [{"content-type", "application/json"}],
    Len = [{"content-length", integer_to_list(byte_size(?BODY_A))}],
    Post = fun(Target, Headers) ->
        {Status, H1, B} = geo_ct_http:request("POST", Target, Headers ++ Len, ?BODY_A),
        Status = 401,
        ?BODY_401 = B,
        nomatch = binary:match(B, Good),
        maps:get(<<"www-authenticate">>, H1)
    end,
    Bearer = fun(Token) -> {"authorization", <<"Bearer ", Token/binary>>} end,
    %% missing: realm only
    ?REALM = Post("/api/locate", Json),
    ?REALM = Post("/api/locate", Json ++ [{"authorization", "Basic dXNlcjpwdw=="}]),
    ?REALM = Post("/api/locate?access_token=" ++ binary_to_list(Good), Json),
    %% invalid: realm plus error="invalid_token"
    lists:foreach(
        fun(Headers) -> ?INVALID = Post("/api/locate", Json ++ Headers) end,
        [
            [Bearer(Expired)],
            [Bearer(Tampered)],
            [Bearer(AlgNone)],
            [Bearer(Other)],
            [{"authorization", "Bearer"}],
            [{"authorization", <<"Bearer  ", Good/binary>>}],
            [Bearer(Good), Bearer(Good)]
        ]
    ),
    %% 401 comes before 415 and before reading a large body.
    ?REALM = Post("/api/locate", [{"content-type", "text/plain"}]),
    {401, _, Big401} = geo_ct_http:request(
        "POST",
        "/api/locate",
        Json ++ [{"content-length", "10240"}],
        binary:copy(<<"a">>, 10240)
    ),
    ?BODY_401 = Big401,
    0 = count_rooms(),
    %% Positive controls: the scheme is case-insensitive.
    {200, _, ?BODY_200} = geo_ct_http:request(
        "POST",
        "/api/locate",
        Json ++ Len ++ [{"authorization", <<"bearer ", Good/binary>>}],
        ?BODY_A
    ),
    {200, _, ?BODY_200} = geo_ct_http:request(
        "POST",
        "/api/locate",
        Json ++ Len ++ [{"authorization", <<"BEARER ", Good/binary>>}],
        ?BODY_A
    ),
    1 = count_rooms().

%%% Places (ADR-031)

places_in_cell(_Config) ->
    Place = fun(Id, Name, Radius, Hash) ->
        {ok, _} = geo_mongo:insert_one(<<"places">>, #{
            <<"_id">> => Id,
            <<"name">> => Name,
            <<"kind">> => <<"library">>,
            <<"radiusM">> => Radius,
            <<"geohash">> => Hash
        })
    end,
    Place(<<"a">>, <<"Central Library">>, 80, <<"u4pruyd">>),
    Place(<<"b">>, <<"Food Court">>, 40, <<"u4pruye">>),
    Place(<<"c">>, unicode:characters_to_binary("Café Nord"), 200.5, <<"u4pruzz">>),
    %% edges of the prefix range, a neighbour, and malformed documents
    Place(<<"d">>, <<"Elsewhere">>, 900, <<"u4prv00">>),
    Place(<<"e">>, 42, 900, <<"u4pruyd">>),
    Place(<<"f">>, <<"No radius">>, <<"big">>, <<"u4pruyd">>),
    Names = fun(Cell) ->
        {200, Headers, Body} = places(<<"{\"cell\":\"", Cell/binary, "\"}">>),
        <<"no-store">> = maps:get(<<"cache-control">>, Headers),
        #{<<"cell">> := Cell, <<"places">> := Places} = json:decode(Body),
        [
            begin
                %% names and kinds only: no position, no id
                #{<<"name">> := Name, <<"kind">> := <<"library">>} = P,
                2 = map_size(P),
                Name
            end
         || P <- Places
        ]
    end,
    [<<"Central Library">>] = Names(<<"u4pruyd">>),
    [<<"Food Court">>] = Names(<<"u4pruye">>),
    [<<"Central Library">>, <<"Food Court">>] = Names(<<"u4pruy">>),
    [<<"Caf", _/binary>>, <<"Central Library">>, <<"Food Court">>] = Names(<<"u4pru">>),
    [] = Names(<<"gcpvj">>),
    %% at most five, the largest first
    [
        Place(<<"many", (integer_to_binary(N))/binary>>, integer_to_binary(N), N, <<"s000000">>)
     || N <- lists:seq(1, 8)
    ],
    [<<"8">>, <<"7">>, <<"6">>, <<"5">>, <<"4">>] = Names(<<"s0000">>),
    %% asking is not locating
    0 = count_rooms(),
    {true, _} = run_command(#{
        <<"delete">> => <<"places">>,
        <<"deletes">> => [#{<<"q">> => #{}, <<"limit">> => 0}]
    }).

places_rejects(_Config) ->
    Good = <<"{\"cell\":\"u4pruyd\"}">>,
    Json = [{"content-type", "application/json"}],
    Len = [{"content-length", integer_to_list(byte_size(Good))}],
    {401, _, ?BODY_401} = geo_ct_http:request("POST", "/api/places", Json ++ Len, Good),
    {401, _, ?BODY_401} = geo_ct_http:request(
        "POST", "/api/places", [auth(token_for(<<"alice">>)) | Json ++ Len], Good
    ),
    {405, Allow, _} = geo_ct_http:request("GET", "/api/places?cell=u4pruyd", [], <<>>),
    <<"POST">> = maps:get(<<"allow">>, Allow),
    {400, _, _} = geo_ct_http:request(
        "POST", "/api/places?cell=u4pruyd", [auth(token()) | Json ++ Len], Good
    ),
    {415, _, _} = geo_ct_http:request("POST", "/api/places", [auth(token()) | Len], Good),
    {413, _, _} = places(binary:copy(<<" ">>, 65)),
    [
        {400, _, _} = places(Bad)
     || Bad <- [
            <<"nope">>,
            <<"[]">>,
            <<"{}">>,
            <<"{\"cell\":7}">>,
            <<"{\"cell\":null}">>,
            <<"{\"cell\":\"\"}">>,
            <<"{\"cell\":\"u4pr\"}">>,
            <<"{\"cell\":\"u4pruyd0\"}">>,
            <<"{\"cell\":\"U4PRUYD\"}">>,
            <<"{\"cell\":\"u4prua!\"}">>,
            <<"{\"cell\":{\"$gt\":\"\"}}">>,
            <<"{\"cell\":\"u4pruyd\",\"x\":1}">>
        ]
    ],
    ok.

places_bucket_429(_Config) ->
    Token = token(),
    Ask = fun() -> places(Token, <<"{\"cell\":\"u4pruyd\"}">>) end,
    {200, _, _} = Ask(),
    {200, _, _} = Ask(),
    {429, Headers, _} = Ask(),
    true = binary_to_integer(maps:get(<<"retry-after">>, Headers)) > 0,
    %% another user's bucket is untouched
    {200, _, _} = places(<<"{\"cell\":\"u4pruyd\"}">>).

places_mongo_down_503(_Config) ->
    {503, Headers, _} = places(<<"{\"cell\":\"u4pruyd\"}">>),
    <<"5">> = maps:get(<<"retry-after">>, Headers).

report_saved_once(_Config) ->
    {200, _, _} = locate(?BODY_A),
    Body = report_body(<<"r_nbb4vyrjjtcyurctiqll4i5p6l">>, <<"CL2O6VH0J1G1">>, <<"spam">>),
    Token = token(),
    {204, Headers, <<>>} = report(Token, Body),
    <<"no-store">> = maps:get(<<"cache-control">>, Headers),
    {ok, [Doc]} = geo_mongo:find(<<"reports">>, #{}, #{}, 10),
    %% Exactly these: not the reporter, no cell, no nickname (ADR-033).
    [<<"_id">>, <<"createdAt">>, <<"messageId">>, <<"reason">>, <<"roomId">>] =
        lists:sort(maps:keys(Doc)),
    #{
        <<"roomId">> := <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>,
        <<"messageId">> := <<"CL2O6VH0J1G1">>,
        <<"reason">> := <<"spam">>,
        <<"createdAt">> := {_, _, _}
    } = Doc,
    %% the same report again changes nothing; another user's, or another message, is another one
    {204, _, _} = report(Token, Body),
    {ok, [Doc]} = geo_mongo:find(<<"reports">>, #{}, #{}, 10),
    {204, _, _} = report(token(), Body),
    {204, _, _} = report(
        Token, report_body(<<"r_nbb4vyrjjtcyurctiqll4i5p6l">>, <<"other">>, <<"other">>)
    ),
    {ok, Docs} = geo_mongo:find(<<"reports">>, #{}, #{}, 10),
    3 = length(Docs).

report_rejects(_Config) ->
    {200, _, _} = locate(?BODY_A),
    Room = <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>,
    Good = report_body(Room, <<"m1">>, <<"spam">>),
    Json = [
        {"content-type", "application/json"},
        {"content-length", integer_to_list(byte_size(Good))}
    ],
    {401, _, ?BODY_401} = geo_ct_http:request("POST", "/api/report", Json, Good),
    {405, Allow, _} = geo_ct_http:request("GET", "/api/report", [], <<>>),
    <<"POST">> = maps:get(<<"allow">>, Allow),
    {400, _, _} = geo_ct_http:request("POST", "/api/report?x=1", [auth(token()) | Json], Good),
    {413, _, _} = report(token(), binary:copy(<<" ">>, 513)),
    %% a room nobody has been placed in
    {404, _, _} = report(
        token(), report_body(binary:replace(Room, <<"nbb">>, <<"aaa">>), <<"m1">>, <<"spam">>)
    ),
    [
        {400, _, _} = report(token(), Bad)
     || Bad <- [
            <<"nope">>,
            <<"{}">>,
            report_body(<<"lobby">>, <<"m1">>, <<"spam">>),
            report_body(Room, <<>>, <<"spam">>),
            report_body(Room, binary:copy(<<"a">>, 129), <<"spam">>),
            report_body(Room, <<"a b">>, <<"spam">>),
            report_body(Room, <<"m1">>, <<"boring">>),
            report_body(Room, #{<<"$gt">> => <<>>}, <<"spam">>),
            report_body(Room, <<"m1">>, 7),
            binary:replace(Good, <<"}">>, <<",\"x\":1}">>),
            binary:replace(Good, <<"@">>, <<"@evil.">>)
        ]
    ],
    {ok, []} = geo_mongo:find(<<"reports">>, #{<<"messageId">> => <<"m1">>}, #{}, 10).

report_bucket_429(_Config) ->
    Token = token(),
    {400, _, _} = report(Token, <<"{}">>),
    {400, _, _} = report(Token, <<"{}">>),
    {429, Headers, _} = report(Token, <<"{}">>),
    true = binary_to_integer(maps:get(<<"retry-after">>, Headers)) > 0.

report_mongo_down_503(_Config) ->
    {503, Headers, _} = report(
        token(), report_body(<<"r_nbb4vyrjjtcyurctiqll4i5p6l">>, <<"m1">>, <<"spam">>)
    ),
    <<"5">> = maps:get(<<"retry-after">>, Headers).

method_405(_Config) ->
    lists:foreach(
        fun(Method) ->
            {405, H, B} = geo_ct_http:request(
                Method, "/api/locate", [{"content-length", "0"}], <<>>
            ),
            <<"POST">> = maps:get(<<"allow">>, H),
            case Method of
                "HEAD" -> <<>> = B;
                _ -> #{<<"error">> := <<"method_not_allowed">>} = json:decode(B)
            end
        end,
        ["GET", "PUT", "HEAD", "OPTIONS"]
    ),
    0 = count_rooms().

validation(_Config) ->
    Token = token(),
    Sent = fun(Headers, Body) ->
        remember_body(Body),
        geo_ct_http:request("POST", "/api/locate", [auth(Token) | Headers], Body)
    end,
    Json = [{"content-type", "application/json"}],
    WithLen = fun(Body) -> Json ++ [{"content-length", integer_to_list(byte_size(Body))}] end,
    Post = fun(Body) -> Sent(WithLen(Body), Body) end,
    %% query string
    {400, _, Q} = geo_ct_http:request(
        "POST",
        "/api/locate?x=1",
        [auth(Token) | WithLen(?BODY_A)],
        ?BODY_A
    ),
    #{
        <<"error">> := <<"invalid_request">>,
        <<"message">> := <<"Query parameters are not accepted.">>
    } =
        json:decode(Q),
    %% content type
    {415, _, B415} = Sent(
        [{"content-type", "text/plain"}, {"content-length", integer_to_list(byte_size(?BODY_A))}],
        ?BODY_A
    ),
    #{<<"error">> := <<"unsupported_media_type">>} = json:decode(B415),
    %% size cap: 257 bytes by content-length and chunked; exactly 256 is fine
    Pad = fun(N) -> binary:copy(<<" ">>, N - byte_size(?BODY_A)) end,
    Big = <<(?BODY_A)/binary, (Pad(257))/binary>>,
    257 = byte_size(Big),
    {413, _, B413a} = Post(Big),
    #{<<"error">> := <<"payload_too_large">>} = json:decode(B413a),
    {413, _, B413b} = Sent(Json ++ [{"transfer-encoding", "chunked"}], geo_ct_http:chunked(Big)),
    #{<<"error">> := <<"payload_too_large">>} = json:decode(B413b),
    Exact = <<(?BODY_A)/binary, (Pad(256))/binary>>,
    256 = byte_size(Exact),
    {200, _, ?BODY_200} = Post(Exact),
    %% from here on nothing may be written
    ok = delete_all_rooms(),
    %% JSON
    lists:foreach(
        fun(Bad) ->
            {400, _, B} = Post(Bad),
            #{<<"error">> := <<"invalid_json">>} = json:decode(B)
        end,
        [<<"{bad">>, <<"[]">>, <<"{\"lat\":1e400,\"lng\":0}">>]
    ),
    %% shape
    lists:foreach(
        fun(Bad) ->
            {400, _, B} = Post(Bad),
            #{<<"error">> := <<"invalid_request">>} = json:decode(B),
            nomatch = string:find(B, ?A_LAT),
            nomatch = string:find(B, "57.6491999")
        end,
        [
            <<"{\"lat\":57.6491137,\"lng\":10.4074419,\"foo\":1}">>,
            <<"{\"lat\":\"57.6491999\",\"lng\":10.4074419}">>,
            <<"{\"lat\":57.6491137}">>,
            <<"{\"lat\":57.6491137,\"lng\":10.4074419,\"range\":\"Block\"}">>,
            <<"{\"lat\":57.6491137,\"lng\":10.4074419,\"accuracy\":-1}">>
        ]
    ),
    %% location
    lists:foreach(
        fun(Bad) ->
            {400, _, B} = Post(Bad),
            #{<<"error">> := <<"invalid_location">>} = json:decode(B),
            nomatch = string:find(B, "90.0000173"),
            nomatch = string:find(B, "180.0000419")
        end,
        [
            <<"{\"lat\":90.0000173,\"lng\":10.4074419}">>,
            <<"{\"lat\":57.6491137,\"lng\":-180.0000419}">>
        ]
    ),
    0 = count_rooms().

%% cowlib accepts a quoted charset with invalid UTF-8; that must be a 415, not a crash (the
%% charset check once called string:lowercase/1, which raises on such bytes).
bad_charset_415(Config) ->
    Token = token(),
    Len = integer_to_list(byte_size(?BODY_A)),
    lists:foreach(
        fun(ContentType) ->
            {415, _, B} = geo_ct_http:request(
                "POST",
                "/api/locate",
                [auth(Token), {"content-type", ContentType}, {"content-length", Len}],
                ?BODY_A
            ),
            #{<<"error">> := <<"unsupported_media_type">>} = json:decode(B)
        end,
        [
            <<"application/json; charset=\"", 255, "\"">>,
            <<"application/json; charset=\"", 195, 40, "\"">>,
            <<"application/json; charset=latin-1">>
        ]
    ),
    timer:sleep(300),
    Events = events_since(Config),
    [] = [E || #{msg := {report, #{label := {proc_lib, crash}}}} = E <- Events],
    lists:foreach(
        fun(T) -> nomatch = string:find(T, "had its request process") end, texts(Events)
    ),
    0 = count_rooms().

mongo_unavailable_503(_Config) ->
    {503, H, B} = locate(?BODY_A),
    <<"5">> = maps:get(<<"retry-after">>, H),
    #{<<"error">> := <<"service_unavailable">>} = json:decode(B),
    %% Mongo is touched first: no admin call is made.
    [] = geo_fake_mim:calls(),
    %% A bad token is still a 401: auth does not need Mongo.
    {401, _, _} = geo_ct_http:request(
        "POST",
        "/api/locate",
        [
            {"content-type", "application/json"},
            {"content-length", integer_to_list(byte_size(?BODY_A))},
            {"authorization", "Bearer not.a.token"}
        ],
        ?BODY_A
    ).

%% Room names are opaque (ADR-023): the same cell gives the same name, another cell another,
%% the shape is r_ + 26 base32 characters, and the name is what geo_room_name computes.
opaque_room_names(_Config) ->
    {200, _, A} = locate(?BODY_A),
    {200, _, B} = locate(?BODY_B),
    {200, _, C} = locate(?BODY_C),
    JidA = room_of(A),
    JidA = room_of(B),
    JidC = room_of(C),
    true = JidA =/= JidC,
    match = re_find(JidA, "^r_[a-z2-7]{26}@muc\\.chaterl\\.localhost$"),
    match = re_find(JidC, "^r_[a-z2-7]{26}@muc\\.chaterl\\.localhost$"),
    {ok, CellA} = geo_cell:parse_cell(7, <<"u4pruyd">>),
    JidA = geo_room_name:room_jid(geo_test_rooms:key(), CellA, <<"muc.chaterl.localhost">>),
    JidA = <<"r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost">>,
    %% no geohash shows in a name
    nomatch = re_find(JidA, "u4pru"),
    nomatch = re_find(JidC, "u09|u4pru").

%% A new cell takes the slow path; the user variable is the token's subject, the room the 200's.
grants_membership(_Config) ->
    Sub = new_sub(),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    ?BODY_200 = Body,
    #{<<"room_jid">> := RoomJid} = json:decode(Body),
    [set_member, create, configure, exit, set_member] = ops(),
    %% the fake MIM only ever saw the opaque room (ADR-023)
    RoomJid = ?ROOM_A,
    Domain = <<?DOMAIN>>,
    UserJid = <<Sub/binary, "@", Domain/binary>>,
    [First, Create, Configure, Exit, Second] = geo_fake_mim:calls(),
    #{vars := #{<<"room">> := RoomJid, <<"user">> := UserJid}} = First,
    #{vars := #{<<"room">> := RoomJid, <<"user">> := UserJid}} = Second,
    #{
        vars := #{
            <<"room">> := RoomJid,
            <<"owner">> := <<"nearby-rooms@", ?DOMAIN, "/geo_service">>,
            <<"nick">> := <<"Nearby">>
        }
    } = Create,
    #{vars := #{<<"room">> := RoomJid, <<"config">> := Config}} = Configure,
    Config = geo_xmpp_admin:room_config(),
    #{vars := #{<<"room">> := RoomJid, <<"nick">> := <<"Nearby">>}} = Exit,
    %% the admin credentials are sent on every call
    true = lists:all(fun(#{auth := A}) -> A =:= expected_auth() end, geo_fake_mim:calls()).

%% The room is loaded now: the second locate needs one call and answers the same bytes.
same_cell_one_set_member(_Config) ->
    {200, _, First} = locate_as(new_sub(), ?BODY_A),
    ok = geo_fake_mim:reset_calls(),
    {200, _, Second} = locate_as(new_sub(), ?BODY_B),
    First = Second,
    [set_member] = ops().

admin_unavailable_503(_Config) ->
    ok = geo_fake_mim:set_mode(http503),
    {503, H, B} = locate(?BODY_A),
    <<"5">> = maps:get(<<"retry-after">>, H),
    #{<<"error">> := <<"service_unavailable">>} = json:decode(B),
    [set_member] = ops().

admin_unauthorized_500(Config) ->
    ok = geo_fake_mim:set_mode(unauthorized),
    {500, _, B} = locate(?BODY_A),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    [set_member] = ops(),
    timer:sleep(300),
    no_leak(Config).

%% A room that does not have the right config never gets a member.
configure_mismatch_500(Config) ->
    ok = geo_fake_mim:set_mode(configure_mismatch),
    {500, _, B} = locate(?BODY_A),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    [set_member, create, configure] = ops(),
    timer:sleep(300),
    Events = events_since(Config),
    [#{step := configure_room, reason := bad_response}] =
        [R || #{msg := {report, #{event := room_access_failed} = R}} <- Events],
    no_leak(Config).

slow_room_503(_Config) ->
    ok = geo_fake_mim:set_mode(slow_room),
    Start = erlang:monotonic_time(millisecond),
    {503, H, _} = locate(?BODY_A),
    Elapsed = erlang:monotonic_time(millisecond) - Start,
    <<"5">> = maps:get(<<"retry-after">>, H),
    true = Elapsed < 9000.

%% Valid signature, but not a pseudonymous identity: same 401 as a bad token, no admin call.
non_pseudonymous_sub_401(_Config) ->
    lists:foreach(
        fun(Sub) ->
            {Token, _} = geo_auth:issue(Sub, <<?JWT_SECRET>>, erlang:system_time(second)),
            {401, H, ?BODY_401} = geo_ct_http:request(
                "POST",
                "/api/locate",
                [
                    auth(Token),
                    {"content-type", "application/json"},
                    {"content-length", integer_to_list(byte_size(?BODY_A))}
                ],
                ?BODY_A
            ),
            ?INVALID = maps:get(<<"www-authenticate">>, H)
        end,
        [
            <<"alice">>,
            <<"U0123456789ABCDEF0123456789ABCDEF">>,
            <<"u0123456789abcdef0123456789abcde">>,
            <<"u0123456789abcdef0123456789abcdeg">>,
            <<"nearby-rooms">>
        ]
    ),
    [] = geo_fake_mim:calls(),
    0 = count_rooms().

%%% Revoke on move (ADR-021) ------------------------------------------------------------------

%% A then C: the user ends as a member of C only; the last admin call is the revoke of A.
move_revokes_old(_Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(BodyA),
    [RoomA] = geo_fake_mim:affs(UserJid),
    ok = geo_fake_mim:reset_calls(),
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    RoomC = room_of(BodyC),
    true = RoomA =/= RoomC,
    %% the 200 has the same shape as ever
    [<<"cell">>, <<"precision">>, <<"range">>, <<"room_jid">>] =
        lists:sort(maps:keys(json:decode(BodyC))),
    <<"{\"cell\":\"", _/binary>> = BodyC,
    [RoomC] = geo_fake_mim:affs(UserJid),
    #{op := set_none, vars := #{<<"room">> := RoomA, <<"user">> := UserJid}} =
        lists:last(geo_fake_mim:calls()),
    {ok, RoomC} = geo_membership:current(UserJid).

same_cell_no_revoke(_Config) ->
    Sub = new_sub(),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    ok = geo_fake_mim:reset_calls(),
    {200, _, BodyB} = locate_as(Sub, ?BODY_B),
    BodyA = BodyB,
    [set_member] = ops(),
    [_] = geo_fake_mim:affs(user_jid(Sub)).

back_and_forth(_Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    {200, _, _} = locate_as(Sub, ?BODY_C),
    {200, _, BodyA2} = locate_as(Sub, ?BODY_A),
    BodyA = BodyA2,
    [RoomA] = geo_fake_mim:affs(UserJid),
    RoomA = room_of(BodyA).

%% A failed revoke never changes the answer; the next locate retries it.
revoke_failure_still_200(_Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(BodyA),
    ok = geo_fake_mim:set_mode(none_503),
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    RoomC = room_of(BodyC),
    true = lists:sort([RoomA, RoomC]) =:= geo_fake_mim:affs(UserJid),
    ok = geo_fake_mim:set_mode(ok),
    ok = geo_fake_mim:reset_calls(),
    {200, _, BodyD} = locate_as(Sub, ?BODY_D),
    RoomD = room_of(BodyD),
    Revoked = lists:sort([
        Room
     || #{op := set_none, vars := #{<<"room">> := Room}} <- geo_fake_mim:calls()
    ]),
    Revoked = lists:sort([RoomA, RoomC]),
    [RoomD] = geo_fake_mim:affs(UserJid).

%% After a MongooseIM restart the old room is not loaded: it is loaded again, then revoked.
revoke_unloaded_room(_Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(BodyA),
    ok = geo_fake_mim:reset(),
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    RoomC = room_of(BodyC),
    [set_member, create, configure, exit, set_member, set_none, create, configure, exit, set_none] =
        ops(),
    [#{vars := #{<<"room">> := RoomA}}, #{vars := #{<<"room">> := RoomA}}] =
        [Call || #{op := set_none} = Call <- geo_fake_mim:calls()],
    [RoomC] = geo_fake_mim:affs(UserJid).

%% Two simultaneous locates for one account run one after the other: both are 200 and the user
%% ends in exactly one room, the one of the request that finished last.
concurrent_same_user(_Config) ->
    %% load both rooms first, so that only the 1 s set_member delay is measured
    {200, _, _} = locate_as(new_sub(), ?BODY_A),
    {200, _, _} = locate_as(new_sub(), ?BODY_C),
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    ok = geo_fake_mim:set_mode(slow_member),
    Parent = self(),
    Start = erlang:monotonic_time(millisecond),
    Run = fun(Tag, Body) ->
        spawn(fun() ->
            Result = locate_as(Sub, Body),
            Parent ! {Tag, erlang:monotonic_time(millisecond), Result}
        end)
    end,
    Run(first, ?BODY_A),
    timer:sleep(50),
    Run(second, ?BODY_C),
    [{T1, R1}, {T2, R2}] = [collect(Tag) || Tag <- [first, second]],
    {200, _, B1} = R1,
    {200, _, B2} = R2,
    true = erlang:max(T1, T2) - Start < 4000,
    Winner =
        case T1 > T2 of
            true -> room_of(B1);
            false -> room_of(B2)
        end,
    [Winner] = geo_fake_mim:affs(UserJid).

collect(Tag) ->
    receive
        {Tag, Time, Result} -> {Time, Result}
    after 12000 -> ct:fail({no_answer, Tag})
    end.

%% Somebody holds the user's lock for longer than the deadline: 503 with retry-after, no admin
%% call, and the waiter is gone afterwards (another user was never affected).
lock_timeout_503(_Config) ->
    {200, _, _} = locate_as(new_sub(), ?BODY_C),
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    Far = erlang:monotonic_time(millisecond) + 60000,
    ok = geo_membership:acquire(UserJid, Far),
    ok = geo_fake_mim:reset_calls(),
    Start = erlang:monotonic_time(millisecond),
    {503, H, B} = locate_as(Sub, ?BODY_C),
    Elapsed = erlang:monotonic_time(millisecond) - Start,
    true = Elapsed < 9000,
    true = Elapsed > 6000,
    <<"5">> = maps:get(<<"retry-after">>, H),
    #{<<"error">> := <<"service_unavailable">>} = json:decode(B),
    [] = geo_fake_mim:calls(),
    %% another user is served at once
    Start2 = erlang:monotonic_time(millisecond),
    {200, _, _} = locate_as(new_sub(), ?BODY_C),
    true = erlang:monotonic_time(millisecond) - Start2 < 2000,
    %% the holder lets go: the user can locate again
    ok = geo_membership:release(UserJid),
    {200, _, _} = locate_as(Sub, ?BODY_C).

%% A user whose MongooseIM calls hang fails with 503 within the deadline and leaves no lock
%% behind: the very next locate of the same account works.
slow_user_503_releases_lock(_Config) ->
    {200, _, _} = locate_as(new_sub(), ?BODY_C),
    Sub = new_sub(),
    ok = geo_fake_mim:set_mode({slow_for, user_jid(Sub)}),
    Start = erlang:monotonic_time(millisecond),
    {503, H, _} = locate_as(Sub, ?BODY_C),
    true = erlang:monotonic_time(millisecond) - Start < 9000,
    <<"5">> = maps:get(<<"retry-after">>, H),
    ok = geo_fake_mim:set_mode(ok),
    Start2 = erlang:monotonic_time(millisecond),
    {200, _, _} = locate_as(Sub, ?BODY_C),
    true = erlang:monotonic_time(millisecond) - Start2 < 2000.

%% One user's hung MongooseIM call must not delay anyone else (no shared HTTP keep-alive queue).
slow_user_does_not_block_others(_Config) ->
    {200, _, _} = locate_as(new_sub(), ?BODY_C),
    Slow = new_sub(),
    Other = new_sub(),
    ok = geo_fake_mim:set_mode({slow_for, user_jid(Slow)}),
    Self = self(),
    _ = spawn_link(fun() -> Self ! {slow_done, locate_as(Slow, ?BODY_C)} end),
    timer:sleep(300),
    Start = erlang:monotonic_time(millisecond),
    {200, _, _} = locate_as(Other, ?BODY_C),
    Elapsed = erlang:monotonic_time(millisecond) - Start,
    ct:pal("other user's locate took ~p ms while another user's call hung", [Elapsed]),
    ok = geo_fake_mim:set_mode(ok),
    receive
        {slow_done, {503, _, _}} -> ok
    after 10000 -> ct:fail(slow_user_never_finished)
    end,
    true = Elapsed < 2000.

%% The tracker lost its table: the next move cannot revoke what it forgot, but still answers 200.
owner_restart_forgets(_Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    Old = whereis(geo_membership),
    true = is_pid(Old),
    exit(Old, kill),
    New = wait_restarted(Old, 50),
    true = New =/= Old,
    ok = geo_fake_mim:reset_calls(),
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    [] = [Op || Op <- ops(), Op =:= set_none],
    true = lists:sort([room_of(BodyA), room_of(BodyC)]) =:= geo_fake_mim:affs(UserJid),
    {ok, RoomC1} = geo_membership:current(UserJid),
    RoomC1 = room_of(BodyC),
    {_, New, worker, _} = lists:keyfind(
        geo_membership, 1, supervisor:which_children(geo_service_sup)
    ).

wait_restarted(_Old, 0) ->
    ct:fail(geo_membership_not_restarted);
wait_restarted(Old, N) ->
    case whereis(geo_membership) of
        Pid when is_pid(Pid), Pid =/= Old ->
            Pid;
        _ ->
            timer:sleep(100),
            wait_restarted(Old, N - 1)
    end.

room_of(Body) ->
    #{<<"room_jid">> := RoomJid} = json:decode(Body),
    RoomJid.

user_jid(Sub) ->
    <<Sub/binary, "@", ?DOMAIN>>.

%% (a) the "after decoding" crash: the exception reason carries the decoded body.
crash_in_cell_for(Config) ->
    ok = meck:new(geo_locate, [passthrough]),
    %% The reason carries the coordinates both as bare floats and under lat/lng keys: the bare
    %% floats are exactly what the logger backstop cannot mask, so only the guarded handler
    %% keeps them out of the logs.
    ok = meck:expect(
        geo_locate,
        cell_for,
        fun(#{<<"lat">> := Lat, <<"lng">> := Lng} = Body) ->
            meck:exception(error, {injected, Lat, Lng, Body})
        end
    ),
    Injected =
        {injected, 57.6491137, 10.4074419, #{<<"lat">> => 57.6491137, <<"lng">> => 10.4074419}},
    %% Control: run through the backstop filter, the bare floats are still there.
    #{msg := {report, Filtered}} = geo_log_redact:filter(
        #{level => error, msg => {report, #{r => Injected}}, meta => #{}},
        geo_log_redact:args([])
    ),
    true = string:find(printed(Filtered), ?A_LAT) =/= nomatch,
    {500, _, B} = locate(?BODY_A),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    %% locate_crashed is logged synchronously before the reply; the sleep only waits for
    %% Cowboy's asynchronous lines.
    timer:sleep(300),
    #{class := error, reason := injected} = one_crash(Config),
    1 = meck:num_calls(geo_locate, cell_for, '_'),
    no_leak(Config),
    0 = count_rooms().

%% (b) function_clause: the top stack frame holds the argument values.
crash_function_clause_with_args(Config) ->
    ok = meck:new(geo_locate, [passthrough]),
    ok = meck:expect(geo_locate, cell_for, fun(#{<<"lat">> := Lat, <<"lng">> := Lng}) ->
        erlang:error(function_clause, [Lat, Lng])
    end),
    {500, _, B} = locate(?BODY_A),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    %% locate_crashed is logged synchronously before the reply; the sleep only waits for
    %% Cowboy's asynchronous lines.
    timer:sleep(300),
    #{class := error, reason := function_clause} = one_crash(Config),
    1 = meck:num_calls(geo_locate, cell_for, '_'),
    no_leak(Config),
    0 = count_rooms().

%% (c) an unexpected return from the store goes to the catch as case_clause.
crash_case_clause_after_store(Config) ->
    ok = meck:new(geo_store, [passthrough]),
    ok = meck:expect(geo_store, touch_room, fun(_Id, _Precision) -> {ok, bogus} end),
    {500, _, B} = locate(?BODY_A),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    %% locate_crashed is logged synchronously before the reply; the sleep only waits for
    %% Cowboy's asynchronous lines.
    timer:sleep(300),
    #{class := error, reason := case_clause} = one_crash(Config),
    1 = meck:num_calls(geo_store, touch_room, '_'),
    no_leak(Config).

%% (d) the access step crashes with the user and room in the reason.
crash_in_room_access(Config) ->
    ok = meck:new(geo_room_access, [passthrough]),
    ok = meck:expect(geo_room_access, assign, fun(_Ctx, Room, User) ->
        meck:exception(error, {injected, Room, User})
    end),
    {500, _, B} = locate(?BODY_A),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    timer:sleep(300),
    #{class := error, reason := injected} = one_crash(Config),
    1 = meck:num_calls(geo_room_access, assign, '_'),
    no_leak(Config),
    nomatch = re_find(printed(events_since(Config)), "r_[a-z2-7]{26}|u4pruyd"),
    %% The filter masks a logged room name as [REDACTED:room]; seeing that mask means a leak.
    nomatch = re_find(printed(events_since(Config)), "REDACTED:room"),
    nomatch = re_find(printed(events_since(Config)), "u[0-9a-f]{32}").

%% Last: everything captured during the suite, with the logger at debug.
logs_contain_no_coordinates(_Config) ->
    %% Controls: the backstop filter is live, so a coordinate logged on purpose comes out masked.
    logger:error(#{body => #{<<"lat">> => 57.6491137}}),
    logger:error("~s", ["{\"lat\":57.6491137}"]),
    timer:sleep(300),
    Events = geo_fake_mim:log_events(),
    Texts = texts(Events),
    ct:pal("~b log events captured", [length(Events)]),
    true = lists:any(fun(T) -> string:find(T, "[REDACTED]") =/= nomatch end, Texts),
    lists:foreach(
        fun(Needle) ->
            lists:foreach(fun(Text) -> nomatch = string:find(Text, Needle) end, Texts)
        end,
        needles()
    ),
    %% The only locate_* event our code logs is the sanitised crash summary.
    Names = [Name || #{msg := {report, #{event := Name}}} <- Events, is_locate(Name)],
    true = lists:member(locate_crashed, Names),
    [locate_crashed] = lists:usort(Names),
    %% No revoke or tracking failure was logged by any case (they are all silent or recovered);
    %% membership_expiry_done is the expiry group's own summary (ADR-027).
    [] = [
        Name
     || #{msg := {report, #{event := Name}}} <- Events,
        is_atom(Name),
        Name =:= room_revoke_failed orelse
            (lists:prefix("membership_", atom_to_list(Name)) andalso
                Name =/= membership_expiry_done)
    ],
    %% Neither a room JID nor a pseudonymous subject is ever logged.
    lists:foreach(
        fun(T) ->
            nomatch = re_find(T, "r_[a-z2-7]{26}|u4pru|g7_"),
            nomatch = re_find(T, "REDACTED:room"),
            nomatch = re_find(T, "u[0-9a-f]{32}")
        end,
        Texts
    ),
    %% No Cowboy crash line and no crash report for a request process.
    lists:foreach(fun(T) -> nomatch = string:find(T, "had its request process") end, Texts),
    %% The Mongo driver's own processes may log a noproc crash while the application is stopped
    %% (the reconcile group restarts it several times); they are still covered by the text scans
    %% above.
    [] = [
        E
     || #{msg := {report, #{label := {proc_lib, crash}, report := [Info | _]}}} = E <- Events,
        not lists:member(geo_mongo_topology, proplists:get_value(ancestors, Info, []))
    ],
    [] = [E || #{msg := {report, #{label := {proc_lib, crash}, report := []}}} = E <- Events].

%%% Reconciliation (ADR-022) ----------------------------------------------------------------
%% The reconciler runs only in these cases (init_per_testcase stops it elsewhere, so that the
%% exact admin call sequences asserted by the other cases are not disturbed by on-load
%% reconciles). The fake keeps loaded rooms, affiliations and occupants across an application
%% restart, like MongooseIM does across a geo_service restart; geo_membership's table is lost.

%% A member of a loaded room that geo_service does not track and who is not in the room is
%% revoked after a restart.
reconcile_revokes_absent_after_restart(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    [RoomA] = geo_fake_mim:affs(UserJid),
    restart_app(Config, 3600000),
    ok = wait_until(fun() -> geo_membership:current(UserJid) =:= none end, 3000),
    ok = geo_fake_mim:reset_calls(),
    {ok, #{revoked := Revoked, adopted := 0}} = geo_reconcile:sweep_now(),
    true = Revoked >= 1,
    [] = geo_fake_mim:affs(UserJid),
    [#{vars := #{<<"room">> := RoomA, <<"user">> := UserJid}}] =
        [Call || #{op := set_none} = Call <- geo_fake_mim:calls()],
    [#{event := reconcile_done}] = reconcile_events(Config, reconcile_done),
    reconcile_logs_clean(Config).

%% ADR-021 AC10 residual: a user who is in the room at the restart is adopted, so the next move
%% revokes that room (and the room kicks them with 321).
reconcile_adopts_present_then_move_revokes(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(BodyA),
    ok = geo_fake_mim:set_occupant(RoomA, <<UserJid/binary, "/web">>),
    restart_app(Config, 3600000),
    ok = geo_fake_mim:reset_calls(),
    {ok, #{adopted := 1, revoked := 0}} = geo_reconcile:sweep_now(),
    [RoomA] = geo_fake_mim:affs(UserJid),
    {ok, RoomA} = geo_membership:current(UserJid),
    [] = [Call || #{op := set_none} = Call <- geo_fake_mim:calls()],
    [_] = geo_fake_mim:occupants(RoomA),
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    RoomC = room_of(BodyC),
    [RoomC] = geo_fake_mim:affs(UserJid),
    [] = geo_fake_mim:occupants(RoomA),
    true = lists:any(
        fun
            (#{op := set_none, vars := #{<<"room">> := R, <<"user">> := U}}) ->
                R =:= RoomA andalso U =:= UserJid;
            (_) ->
                false
        end,
        geo_fake_mim:calls()
    ),
    reconcile_logs_clean(Config).

%% Loaded cell room with an absent and a present member; lobby and a foreign-domain room with
%% members are never read or written; the owner is never touched.
reconcile_unknown_memberships(Config) ->
    W = user_jid(new_sub()),
    V = user_jid(new_sub()),
    LobbyMember = user_jid(new_sub()),
    Alice = <<"alice@", ?DOMAIN>>,
    Lobby = <<"lobby@muc.", ?DOMAIN>>,
    Foreign = geo_test_rooms:jid(<<"u4pruyd">>, <<"muc.evil.example">>),
    ok = geo_fake_mim:load_room(?ROOM_A),
    ok = geo_fake_mim:put_aff(?ROOM_A, W),
    ok = geo_fake_mim:put_aff(?ROOM_A, V),
    ok = geo_fake_mim:set_occupant(?ROOM_A, <<V/binary, "/web">>),
    ok = geo_fake_mim:load_room(Lobby),
    ok = geo_fake_mim:put_aff(Lobby, Alice),
    ok = geo_fake_mim:put_aff(Lobby, LobbyMember),
    ok = geo_fake_mim:load_room(Foreign),
    ForeignMember = user_jid(new_sub()),
    ok = geo_fake_mim:put_aff(Foreign, ForeignMember),
    restart_app(Config, 3600000),
    ok = geo_fake_mim:reset_calls(),
    {ok, #{rooms := 1, revoked := 1, adopted := 1}} = geo_reconcile:sweep_now(),
    [] = geo_fake_mim:affs(W),
    [?ROOM_A] = geo_fake_mim:affs(V),
    {ok, ?ROOM_A} = geo_membership:current(V),
    [Lobby] = geo_fake_mim:affs(Alice),
    [Lobby] = geo_fake_mim:affs(LobbyMember),
    [Foreign] = geo_fake_mim:affs(ForeignMember),
    Calls = geo_fake_mim:calls(),
    Rooms = [R || #{vars := #{<<"room">> := R}} <- Calls],
    [] = [R || R <- Rooms, R =:= Lobby orelse R =:= Foreign],
    [] = [
        U
     || #{op := set_none, vars := #{<<"user">> := U}} <- Calls,
        binary:match(U, <<"nearby-rooms">>) =/= nomatch
    ],
    [?ROOM_A] = lists:usort([R || #{op := set_none, vars := #{<<"room">> := R}} <- Calls]),
    reconcile_logs_clean(Config).

%% A tracked user who also holds a membership in another loaded room loses that one.
reconcile_tracked_stale_room(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    RoomC = room_of(BodyC),
    ok = geo_fake_mim:load_room(?ROOM_A),
    ok = geo_fake_mim:put_aff(?ROOM_A, UserJid),
    %% kept can exceed 1: the on-load unit of the room the locate loaded may still be running
    {ok, #{kept := Kept, revoked := 1}} = geo_reconcile:sweep_now(),
    true = Kept >= 1,
    [RoomC] = geo_fake_mim:affs(UserJid),
    {ok, RoomC} = geo_membership:current(UserJid),
    reconcile_logs_clean(Config).

%% An unloaded room is invisible to listRooms: its memberships are left alone (inert).
reconcile_skips_unloaded(Config) ->
    UserJid = user_jid(new_sub()),
    ok = geo_fake_mim:put_aff(?ROOM_A, UserJid),
    ok = geo_fake_mim:reset_calls(),
    {ok, #{rooms := 0, members := 0}} = geo_reconcile:sweep_now(),
    [?ROOM_A] = geo_fake_mim:affs(UserJid),
    [list_rooms] = ops(),
    reconcile_logs_clean(Config).

%% Loading a room reconciles it: the stale member goes within seconds, the locate that loaded it
%% is not slowed, and its own user keeps the membership.
reconcile_on_load(Config) ->
    Stale = user_jid(new_sub()),
    ok = geo_fake_mim:put_aff(?ROOM_A, Stale),
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    Start = erlang:monotonic_time(millisecond),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    true = erlang:monotonic_time(millisecond) - Start < 2000,
    ?ROOM_A = room_of(Body),
    ok = wait_until(fun() -> geo_fake_mim:affs(Stale) =:= [] end, 3000),
    [?ROOM_A] = geo_fake_mim:affs(UserJid),
    {ok, ?ROOM_A} = geo_membership:current(UserJid),
    %% an on-load reconcile logs nothing when it succeeds
    [] = reconcile_events(Config, reconcile_done),
    [] = reconcile_events(Config, reconcile_failed),
    reconcile_logs_clean(Config).

%% A sweep that reaches a user while their locate is in flight waits for the lock and then finds
%% them tracked: their membership is never undone.
reconcile_races_live_locate(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    ok = geo_fake_mim:load_room(?ROOM_A),
    ok = geo_fake_mim:put_aff(?ROOM_A, UserJid),
    ok = geo_fake_mim:set_mode(slow_member),
    ok = geo_fake_mim:reset_calls(),
    Parent = self(),
    _ = spawn_link(fun() -> Parent ! {located, locate_as(Sub, ?BODY_A)} end),
    timer:sleep(200),
    {ok, #{kept := 1}} = geo_reconcile:sweep_now(),
    receive
        {located, {200, _, _}} -> ok
    after 10000 -> ct:fail(locate_never_finished)
    end,
    [?ROOM_A] = geo_fake_mim:affs(UserJid),
    [] = [Call || #{op := set_none} = Call <- geo_fake_mim:calls()],
    {ok, ?ROOM_A} = geo_membership:current(UserJid),
    reconcile_logs_clean(Config).

%% listRoomUsers answers garbage: the occupancy is unknown, so nobody is revoked or adopted.
reconcile_list_users_fail_safe(Config) ->
    W = user_jid(new_sub()),
    ok = geo_fake_mim:load_room(?ROOM_A),
    ok = geo_fake_mim:put_aff(?ROOM_A, W),
    ok = geo_fake_mim:set_mode(users_garbage),
    ok = geo_fake_mim:reset_calls(),
    {ok, #{skipped := 1, revoked := 0, adopted := 0}} = geo_reconcile:sweep_now(),
    [?ROOM_A] = geo_fake_mim:affs(W),
    [] = [Call || #{op := set_none} = Call <- geo_fake_mim:calls()],
    none = geo_membership:current(W),
    [#{step := list_occupants, reason := bad_response}] =
        reconcile_events(Config, reconcile_failed),
    reconcile_logs_clean(Config).

%% MongooseIM is down while geo_service boots: it starts and is ready, one warning per streak,
%% and the sweep succeeds later without a restart.
reconcile_mim_down_at_boot(Config) ->
    ok = geo_fake_mim:set_mode(http503),
    restart_app(Config, 100),
    Sup = whereis(geo_service_sup),
    {200, _, _} = geo_ct_http:request("GET", "/api/health", [], <<>>),
    {200, _, _} = geo_ct_http:request("GET", "/api/ready", [], <<>>),
    ok = wait_until(fun() -> reconcile_events(Config, reconcile_deferred) =/= [] end, 3000),
    W = user_jid(new_sub()),
    ok = geo_fake_mim:load_room(?ROOM_A),
    ok = geo_fake_mim:put_aff(?ROOM_A, W),
    timer:sleep(500),
    [#{retry_in_ms := 5000}] = reconcile_events(Config, reconcile_deferred),
    ok = geo_fake_mim:set_mode(ok),
    ok = wait_until(fun() -> reconcile_events(Config, reconcile_done) =/= [] end, 12000),
    [#{retry_in_ms := 5000}] = reconcile_events(Config, reconcile_deferred),
    [] = geo_fake_mim:affs(W),
    Sup = whereis(geo_service_sup),
    reconcile_logs_clean(Config).

%% geo_membership restarts with an empty table: a sweep rebuilds what it can.
reconcile_owner_restart_sweeps(Config) ->
    restart_app(Config, 100),
    ok = wait_until(fun() -> length(reconcile_events(Config, reconcile_done)) =:= 1 end, 5000),
    W = user_jid(new_sub()),
    ok = geo_fake_mim:load_room(?ROOM_A),
    ok = geo_fake_mim:put_aff(?ROOM_A, W),
    Old = whereis(geo_membership),
    true = is_pid(Old),
    exit(Old, kill),
    _ = wait_restarted(Old, 50),
    ok = wait_until(fun() -> geo_fake_mim:affs(W) =:= [] end, 6000),
    ok = wait_until(fun() -> length(reconcile_events(Config, reconcile_done)) =:= 2 end, 3000),
    reconcile_logs_clean(Config).

%%% Membership expiry and the periodic sweep (ADR-027) ------------------------------------
%% The expiry group runs with a 1.5 s window and a 0.2 s tick. A user who located and never
%% joined is a non-occupant; the fake's occupant rows stand for a joined session.

%% AC2: a tracked non-occupant is revoked and its row deleted within window + tick.
expiry_revokes_non_occupant(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    [RoomA] = geo_fake_mim:affs(UserJid),
    {ok, RoomA} = geo_membership:current(UserJid),
    ok = geo_fake_mim:reset_calls(),
    ok = wait_until(fun() -> geo_fake_mim:affs(UserJid) =:= [] end, 6000),
    ok = wait_until(fun() -> geo_membership:current(UserJid) =:= none end, 3000),
    [#{vars := #{<<"room">> := RoomA, <<"user">> := UserJid}}] =
        [Call || #{op := set_none} = Call <- geo_fake_mim:calls()],
    ok = wait_until(fun() -> expiry_done(Config, expired) >= 1 end, 3000),
    expiry_logs_clean_check(Config).

%% AC3: an occupant is never revoked; its activity time moves forward; no set_none at all.
expiry_keeps_occupant(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    ok = geo_fake_mim:set_occupant(RoomA, <<UserJid/binary, "/web">>),
    {ok, #{active_ms := First}} = geo_membership:entry(UserJid),
    ok = geo_fake_mim:reset_calls(),
    %% three windows
    timer:sleep(4500),
    [RoomA] = geo_fake_mim:affs(UserJid),
    {ok, #{current := RoomA, active_ms := Last}} = geo_membership:entry(UserJid),
    true = Last >= First + 1500,
    [] = [Call || #{op := set_none} = Call <- geo_fake_mim:calls()],
    [_] = geo_fake_mim:occupants(RoomA),
    ok = wait_until(fun() -> expiry_done(Config, kept) >= 1 end, 3000),
    expiry_logs_clean_check(Config).

%% The occupant leaves cleanly (or its ghost is reaped): the next expiry check removes the
%% membership.
expiry_after_occupant_leaves(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    Full = <<UserJid/binary, "/web">>,
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    ok = geo_fake_mim:set_occupant(RoomA, Full),
    timer:sleep(2500),
    [RoomA] = geo_fake_mim:affs(UserJid),
    ok = geo_fake_mim:del_occupant(RoomA, Full),
    ok = wait_until(fun() -> geo_fake_mim:affs(UserJid) =:= [] end, 6000),
    ok = wait_until(fun() -> geo_membership:current(UserJid) =:= none end, 3000),
    expiry_logs_clean_check(Config).

%% AC5: a locate never loses to an expiry unit. The user moves to C just before A's window ends;
%% A is revoked by the move (not by expiry), C is kept because the user is in it.
expiry_vs_live_move(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(BodyA),
    timer:sleep(1600),
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    RoomC = room_of(BodyC),
    ok = geo_fake_mim:set_occupant(RoomC, <<UserJid/binary, "/web">>),
    [RoomC] = geo_fake_mim:affs(UserJid),
    true = RoomA =/= RoomC,
    timer:sleep(3500),
    [RoomC] = geo_fake_mim:affs(UserJid),
    {ok, RoomC} = geo_membership:current(UserJid),
    expiry_logs_clean_check(Config).

%% AC4: a row whose room is unloaded is forgotten with no create, configure or exit call. The
%% membership itself stays in the database (inert) until the room loads again.
expiry_unloaded_room_forgets_without_load(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    ok = geo_fake_mim:reset(),
    ok = wait_until(fun() -> geo_membership:current(UserJid) =:= none end, 6000),
    Loading = [Op || Op <- ops(), lists:member(Op, [create, configure, exit, register])],
    [] = Loading,
    [] = [Call || #{op := set_none} = Call <- geo_fake_mim:calls()],
    [RoomA] = geo_fake_mim:affs(UserJid),
    expiry_logs_clean_check(Config).

%% AC6: MongooseIM down at the check: the row is kept, one reconcile_deferred per streak; the
%% membership expires after recovery.
expiry_mim_down_backoff(Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    ok = geo_fake_mim:set_mode(http503),
    ok = wait_until(fun() -> reconcile_events(Config, reconcile_deferred) =/= [] end, 5000),
    {ok, RoomA} = geo_membership:current(UserJid),
    [RoomA] = geo_fake_mim:affs(UserJid),
    timer:sleep(500),
    [#{retry_in_ms := 5000}] = reconcile_events(Config, reconcile_deferred),
    ok = geo_fake_mim:set_mode(ok),
    ok = wait_until(fun() -> geo_fake_mim:affs(UserJid) =:= [] end, 12000),
    ok = wait_until(fun() -> geo_membership:current(UserJid) =:= none end, 3000),
    [#{retry_in_ms := 5000}] = reconcile_events(Config, reconcile_deferred),
    expiry_logs_clean_check(Config).

%% AC9: no event, status or crash report holds a JID, a room or a cell; new events are atoms
%% and integers.
expiry_logs_clean(Config) ->
    Sub = new_sub(),
    Other = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    {200, _, _} = locate_as(Other, ?BODY_A),
    ok = geo_fake_mim:set_occupant(RoomA, <<UserJid/binary, "/web">>),
    ok = wait_until(
        fun() -> expiry_done(Config, kept) >= 1 andalso expiry_done(Config, expired) >= 1 end, 8000
    ),
    Own = [
        R
     || #{msg := {report, #{event := membership_expiry_done} = R}} <- events_since(Config)
    ],
    true = Own =/= [],
    lists:foreach(
        fun(R) ->
            [busy, event, expired, failed, fresh, gone, kept, skipped] = lists:sort(maps:keys(R))
        end,
        Own
    ),
    lists:foreach(
        fun(R) ->
            maps:foreach(fun(_, V) -> true = is_atom(V) orelse is_integer(V) end, R)
        end,
        Own
    ),
    Status = printed([sys:get_status(geo_reconcile), sys:get_status(geo_membership)]),
    nomatch = re_find(Status, "r_[a-z2-7]{26}|u[0-9a-f]{32}|chaterl\\.localhost"),
    expiry_logs_clean_check(Config).

%% Counts of one outcome in the membership_expiry_done events since the case began.
expiry_done(Config, Key) ->
    lists:sum([
        maps:get(Key, R)
     || #{msg := {report, #{event := membership_expiry_done} = R}} <- events_since(Config)
    ]).

expiry_logs_clean_check(Config) ->
    Events = events_since(Config),
    lists:foreach(
        fun(T) ->
            nomatch = re_find(T, "r_[a-z2-7]{26}|u4pru|g7_"),
            nomatch = re_find(T, "REDACTED:room"),
            nomatch = re_find(T, "u[0-9a-f]{32}")
        end,
        texts(Events)
    ),
    Own = [
        R
     || #{msg := {report, #{event := N} = R}} <- Events,
        is_atom(N),
        lists:prefix("reconcile_", atom_to_list(N)) orelse
            lists:prefix("membership_", atom_to_list(N))
    ],
    lists:foreach(
        fun(R) ->
            maps:foreach(fun(_, V) -> true = is_atom(V) orelse is_integer(V) end, R),
            nomatch = re_find(
                printed(R), "r_[a-z2-7]{26}|u4pru|g7_|muc\\.|chaterl\\.localhost|nearby-rooms"
            )
        end,
        Own
    ),
    [] = [
        N
     || #{msg := {report, #{event := N}}} <- Events,
        is_atom(N),
        N =:= room_revoke_failed orelse N =:= membership_tracking_failed orelse
            N =:= membership_table_full
    ],
    ok.

%% AC7: the periodic sweep (every 500 ms here) revokes an untracked non-occupant member of a room
%% that geo_service did not load (a MongooseIM IQ restore), with no sweep_now and no restart.
periodic_sweep_revokes_iq_restored(Config) ->
    ok = wait_until(fun() -> reconcile_events(Config, reconcile_done) =/= [] end, 5000),
    W = user_jid(new_sub()),
    ok = geo_fake_mim:load_room(?ROOM_A),
    ok = geo_fake_mim:put_aff(?ROOM_A, W),
    none = geo_membership:current(W),
    ok = wait_until(fun() -> geo_fake_mim:affs(W) =:= [] end, 3000),
    ok = wait_until(
        fun() ->
            [R || #{revoked := N} = R <- reconcile_events(Config, reconcile_done), N >= 1] =/= []
        end,
        3000
    ),
    %% and the sweeps keep coming on their own
    ok = wait_until(fun() -> length(reconcile_events(Config, reconcile_done)) >= 3 end, 3000),
    reconcile_logs_clean(Config).

reconcile_events(Config, Name) ->
    [R || #{msg := {report, #{event := N} = R}} <- events_since(Config), N =:= Name].

%% The reconcile events hold atoms and counts only; nothing the reconciler touches is logged.
reconcile_logs_clean(Config) ->
    Events = events_since(Config),
    lists:foreach(
        fun(T) ->
            nomatch = re_find(T, "r_[a-z2-7]{26}|u4pru|g7_"),
            nomatch = re_find(T, "REDACTED:room"),
            nomatch = re_find(T, "u[0-9a-f]{32}")
        end,
        texts(Events)
    ),
    Own = [
        R
     || #{msg := {report, #{event := N} = R}} <- Events,
        is_atom(N),
        lists:prefix("reconcile_", atom_to_list(N))
    ],
    lists:foreach(
        fun(R) ->
            maps:foreach(fun(_, V) -> true = is_atom(V) orelse is_integer(V) end, R),
            nomatch = re_find(
                printed(R), "r_[a-z2-7]{26}|u4pru|g7_|muc\\.|chaterl\\.localhost|nearby-rooms"
            )
        end,
        Own
    ),
    [] = [
        N
     || #{msg := {report, #{event := N}}} <- Events,
        is_atom(N),
        N =:= room_revoke_failed orelse lists:prefix("membership_", atom_to_list(N))
    ],
    ok.

wait_until(Fun, Timeout) when Timeout =< 0 ->
    case Fun() of
        true -> ok;
        false -> ct:fail(wait_until_timeout)
    end;
wait_until(Fun, Timeout) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(100),
            wait_until(Fun, Timeout - 100)
    end.

%% Stop and start the application again (geo_membership's table is lost, the fake keeps its
%% rooms and affiliations) with the given reconcile start delay.
restart_app(Config, Delay) ->
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config), Delay),
    wait_ready(15000).

rate_cases() ->
    [
        locate_bucket_429,
        rate_charges_only_the_right_requests,
        jump_far_is_409_and_touches_nothing,
        jump_near_is_fine_and_far_waits_for_speed,
        jump_authoritative_check_under_the_lock,
        failed_grants_leave_no_move_state,
        geo_rate_restart_fails_open,
        rate_state_and_logs_hold_no_identity
    ].

%% A restart of the geo_rate child empties its table: full buckets, no last cell.
reset_rate() ->
    ok = supervisor:terminate_child(geo_service_sup, geo_rate),
    {ok, _} = supervisor:restart_child(geo_service_sup, geo_rate),
    ok.

expiry_cases() ->
    [
        expiry_revokes_non_occupant,
        expiry_keeps_occupant,
        expiry_after_occupant_leaves,
        expiry_vs_live_move,
        expiry_unloaded_room_forgets_without_load,
        expiry_mim_down_backoff,
        expiry_logs_clean
    ].

reconcile_cases() ->
    [
        reconcile_revokes_absent_after_restart,
        reconcile_adopts_present_then_move_revokes,
        reconcile_unknown_memberships,
        reconcile_tracked_stale_room,
        reconcile_skips_unloaded,
        reconcile_on_load,
        reconcile_races_live_locate,
        reconcile_list_users_fail_safe,
        reconcile_mim_down_at_boot,
        reconcile_owner_restart_sweeps
    ].

%% The reconciler is a supervised child; outside the reconcile group it is stopped (casts to it
%% are silent no-ops) so that on-load reconciles do not add admin calls to the exact sequences
%% the other cases assert.
ensure_reconciler(true) ->
    _ = supervisor:restart_child(geo_service_sup, geo_reconcile),
    ok;
ensure_reconciler(false) ->
    _ = supervisor:terminate_child(geo_service_sup, geo_reconcile),
    ok.

%%% Idle room retirement (ADR-028; the janitor group) -------------------------------------------
%% run_now(0) treats every room touched before "now" as idle.

janitor_retires_idle_empty_room(_Config) ->
    Sub = new_sub(),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    {ok, _} = room_doc(RoomA),
    ok = geo_fake_mim:reset_calls(),
    timer:sleep(5),
    {ok, #{retired := 1} = Counts} = geo_room_janitor:run_now(0),
    1 = maps:size(Counts),
    [list_users, delete_room] = ops(),
    not_found = room_doc(RoomA),
    false = geo_fake_mim:is_loaded(RoomA),
    [] = geo_fake_mim:affs(user_jid(Sub)).

janitor_keeps_occupied_room(_Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    ok = geo_fake_mim:set_occupant(RoomA, <<UserJid/binary, "/web">>),
    {ok, #{<<"lastActiveAt">> := Before}} = room_doc(RoomA),
    timer:sleep(5),
    {ok, #{occupied := 1}} = geo_room_janitor:run_now(0),
    {ok, #{<<"lastActiveAt">> := After}} = room_doc(RoomA),
    true = After > Before,
    true = geo_fake_mim:is_loaded(RoomA),
    [RoomA] = geo_fake_mim:affs(UserJid),
    %% Touched by the janitor: not idle for the next 24 h.
    {ok, #{}} = geo_room_janitor:run_now(86400000).

%% deleteRoom works on loaded rooms only: an unloaded room is loaded, then deleted (with its
%% persistent affiliations).
janitor_loads_unloaded_room_to_delete_it(_Config) ->
    Sub = new_sub(),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    ok = geo_fake_mim:reset(),
    [RoomA] = geo_fake_mim:affs(user_jid(Sub)),
    ok = geo_fake_mim:reset_calls(),
    timer:sleep(5),
    {ok, #{retired := 1}} = geo_room_janitor:run_now(0),
    [list_users, delete_room, create, configure, exit, delete_room] = ops(),
    not_found = room_doc(RoomA),
    false = geo_fake_mim:is_loaded(RoomA),
    [] = geo_fake_mim:affs(user_jid(Sub)).

janitor_skips_fresh_rooms(_Config) ->
    Sub = new_sub(),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    ok = geo_fake_mim:reset_calls(),
    {ok, #{}} = geo_room_janitor:run_now(3600000),
    [] = ops(),
    {ok, _} = room_doc(RoomA).

janitor_delete_failure_restores_the_document(_Config) ->
    Sub = new_sub(),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    {ok, Doc} = room_doc(RoomA),
    ok = geo_fake_mim:set_mode(delete_503),
    timer:sleep(5),
    {ok, #{failed := 1}} = geo_room_janitor:run_now(0),
    {ok, Doc} = room_doc(RoomA),
    true = geo_fake_mim:is_loaded(RoomA),
    ok = geo_fake_mim:set_mode(ok),
    {ok, #{retired := 1}} = geo_room_janitor:run_now(0),
    not_found = room_doc(RoomA).

%% The user is still tracked in the retired room; moving revokes it without bringing it back.
revoke_after_retire_never_recreates(_Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(BodyA),
    timer:sleep(5),
    {ok, #{retired := 1}} = geo_room_janitor:run_now(0),
    {ok, RoomA} = geo_membership:current(UserJid),
    ok = geo_fake_mim:reset_calls(),
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    RoomC = room_of(BodyC),
    [#{vars := #{<<"room">> := RoomA}}] = [C || #{op := set_none} = C <- geo_fake_mim:calls()],
    [] = [
        C
     || #{op := create, vars := #{<<"room">> := R}} = C <- geo_fake_mim:calls(), R =:= RoomA
    ],
    false = geo_fake_mim:is_loaded(RoomA),
    not_found = room_doc(RoomA),
    {ok, RoomC} = geo_membership:current(UserJid),
    [RoomC] = geo_fake_mim:affs(UserJid).

locate_after_retire_recreates(_Config) ->
    Sub = new_sub(),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(Body),
    timer:sleep(5),
    {ok, #{retired := 1}} = geo_room_janitor:run_now(0),
    {200, _, Body} = locate_as(Sub, ?BODY_A),
    {ok, _} = room_doc(RoomA),
    true = geo_fake_mim:is_loaded(RoomA),
    [RoomA] = geo_fake_mim:affs(user_jid(Sub)).

room_doc(RoomJid) ->
    [Id | _] = binary:split(RoomJid, <<"@">>),
    geo_mongo:find_one(<<"rooms">>, #{<<"_id">> => Id}, #{}).

%%% Rate limits and the jump check (ADR-026; the rate group) -----------------------------------
%% locate bucket {3, 1 s}, speed 100 m/s, reset 60 s. A = u4pruyd, C = the next cell east (81.7 m),
%% FAR = London (960 978 m), N = 2 290.55 m north.

locate_bucket_429(_Config) ->
    Sub = new_sub(),
    [{200, _, ?BODY_200} = locate_as(Sub, ?BODY_A) || _ <- lists:seq(1, 3)],
    {429, Headers, Body} = locate_as(Sub, ?BODY_A),
    <<"1">> = maps:get(<<"retry-after">>, Headers),
    <<"no-store">> = maps:get(<<"cache-control">>, Headers),
    <<"application/json">> = maps:get(<<"content-type">>, Headers),
    #{<<"error">> := <<"rate_limited">>, <<"message">> := <<"Too many requests. Try again later.">>} =
        json:decode(Body),
    %% another identity is untouched
    {200, _, ?BODY_200} = locate_as(new_sub(), ?BODY_A),
    %% after the retry-after the same identity is served again
    timer:sleep(1100),
    {200, _, ?BODY_200} = locate_as(Sub, ?BODY_A).

%% 401, 405 and the query-string 400 come before the bucket and cost nothing; a malformed body
%% comes after it and costs a token (the limit is on attempts).
rate_charges_only_the_right_requests(_Config) ->
    Sub = new_sub(),
    Token = token_for(Sub),
    Json = [{"content-type", "application/json"}],
    WithLen = fun(Body) -> Json ++ [{"content-length", integer_to_list(byte_size(Body))}] end,
    [
        {401, _, _} = geo_ct_http:request("POST", "/api/locate", WithLen(?BODY_A), ?BODY_A)
     || _ <- lists:seq(1, 6)
    ],
    [
        {401, _, _} = geo_ct_http:request(
            "POST",
            "/api/locate",
            [{"authorization", "Bearer not.a.token"} | WithLen(?BODY_A)],
            ?BODY_A
        )
     || _ <- lists:seq(1, 6)
    ],
    [
        {400, _, _} = geo_ct_http:request(
            "POST", "/api/locate?x=1", [auth(Token) | WithLen(?BODY_A)], ?BODY_A
        )
     || _ <- lists:seq(1, 6)
    ],
    [
        {405, _, _} = geo_ct_http:request("GET", "/api/locate", [auth(Token)], <<>>)
     || _ <- lists:seq(1, 6)
    ],
    %% all three tokens of the bucket are still there
    [{200, _, ?BODY_200} = locate_as(Sub, ?BODY_A) || _ <- lists:seq(1, 3)],
    {429, _, _} = locate_as(Sub, ?BODY_A),
    %% a fresh identity: three malformed bodies use the three tokens, the fourth request is limited
    Sub2 = new_sub(),
    Bad = <<"{bad">>,
    Malformed = fun() ->
        geo_ct_http:request("POST", "/api/locate", [auth(token_for(Sub2)) | WithLen(Bad)], Bad)
    end,
    [{400, _, _} = Malformed() || _ <- lists:seq(1, 3)],
    {429, _, _} = Malformed().

jump_far_is_409_and_touches_nothing(_Config) ->
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    RoomA = room_of(BodyA),
    ok = geo_fake_mim:reset_calls(),
    1 = count_rooms(),
    {409, Headers, Body} = locate_as(Sub, ?BODY_FAR),
    #{
        <<"error">> := <<"implausible_move">>,
        <<"message">> := <<"This location is too far from your last one. Try again later.">>
    } = json:decode(Body),
    <<"no-store">> = maps:get(<<"cache-control">>, Headers),
    RetryAfter = binary_to_integer(maps:get(<<"retry-after">>, Headers)),
    true = RetryAfter >= 58 andalso RetryAfter =< 60,
    nomatch = string:find(Body, ?FAR_LAT),
    nomatch = string:find(Body, "gcpvj"),
    %% rejected before Mongo and before MongooseIM: no admin call, no new rooms document, the
    %% membership is unchanged
    [] = ops(),
    1 = count_rooms(),
    [RoomA] = geo_fake_mim:affs(UserJid),
    {ok, RoomA} = geo_membership:current(UserJid),
    %% a plausible move right after is fine (the refusal changed no state)
    {200, _, BodyC} = locate_as(Sub, ?BODY_C),
    true = room_of(BodyC) =/= RoomA.

%% 2.29 km at 100 m/s: the excess beyond the allowance takes about 20.7 s.
jump_near_is_fine_and_far_waits_for_speed(_Config) ->
    Sub = new_sub(),
    {200, _, _} = locate_as(Sub, ?BODY_A),
    {409, Headers, _} = locate_as(Sub, ?BODY_N),
    RetryAfter = binary_to_integer(maps:get(<<"retry-after">>, Headers)),
    true = RetryAfter >= 19 andalso RetryAfter =< 21,
    timer:sleep(RetryAfter * 1000),
    {200, _, BodyN} = locate_as(Sub, ?BODY_N),
    #{<<"cell">> := <<"u4r2hf6">>} = json:decode(BodyN).

%% Two requests of one identity at the same time: both pass the lock-free pre-check (nothing is
%% accepted yet); the second is refused under the user's lock once the first has been granted.
jump_authoritative_check_under_the_lock(_Config) ->
    %% load both rooms first (other identities), so that only the 1 s set_member delay is measured
    {200, _, _} = locate_as(new_sub(), ?BODY_A),
    {200, _, BodyFar} = locate_as(new_sub(), ?BODY_FAR),
    RoomFar = room_of(BodyFar),
    Sub = new_sub(),
    UserJid = user_jid(Sub),
    ok = geo_fake_mim:set_mode(slow_member),
    ok = geo_fake_mim:reset_calls(),
    Parent = self(),
    Run = fun(Tag, Body) ->
        spawn(fun() ->
            Result = locate_as(Sub, Body),
            Parent ! {Tag, erlang:monotonic_time(millisecond), Result}
        end)
    end,
    Run(first, ?BODY_A),
    timer:sleep(50),
    Run(second, ?BODY_FAR),
    {_, {200, _, BodyA}} = collect(first),
    {_, {409, Headers, Body}} = collect(second),
    #{<<"error">> := <<"implausible_move">>} = json:decode(Body),
    true = binary_to_integer(maps:get(<<"retry-after">>, Headers)) >= 58,
    [RoomA] = geo_fake_mim:affs(UserJid),
    RoomA = room_of(BodyA),
    %% the far room never got a grant for this user
    [] = [
        C
     || #{op := set_member, vars := #{<<"room">> := R, <<"user">> := U}} = C <-
            geo_fake_mim:calls(),
        R =:= RoomFar,
        U =:= UserJid
    ].

%% Nothing is written unless the grant succeeded: a 503 or a 500 leaves no last cell, so a far
%% move afterwards is the identity's first accepted locate.
failed_grants_leave_no_move_state(_Config) ->
    Sub = new_sub(),
    ok = geo_fake_mim:set_mode(http503),
    {503, _, _} = locate_as(Sub, ?BODY_A),
    ok = geo_fake_mim:set_mode(unauthorized),
    {500, _, _} = locate_as(Sub, ?BODY_A),
    ok = geo_fake_mim:set_mode(ok),
    timer:sleep(1100),
    {200, _, _} = locate_as(Sub, ?BODY_FAR),
    %% and a 409 is not remembered as an accept either: back at A is now the refused move
    timer:sleep(1100),
    {409, _, _} = locate_as(Sub, ?BODY_A).

%% geo_rate restarts empty: no bucket, no last cell. Fail open, by design.
geo_rate_restart_fails_open(_Config) ->
    Sub = new_sub(),
    {200, _, _} = locate_as(Sub, ?BODY_A),
    {409, _, _} = locate_as(Sub, ?BODY_FAR),
    Old = whereis(geo_rate),
    true = is_pid(Old),
    exit(Old, kill),
    New = wait_restarted_rate(Old, 50),
    true = New =/= Old,
    {200, _, _} = locate_as(Sub, ?BODY_FAR).

wait_restarted_rate(_Old, 0) ->
    ct:fail(geo_rate_not_restarted);
wait_restarted_rate(Old, N) ->
    case whereis(geo_rate) of
        Pid when is_pid(Pid), Pid =/= Old ->
            Pid;
        _ ->
            timer:sleep(50),
            wait_restarted_rate(Old, N - 1)
    end.

%% No log event, no status and no table row holds the subject, a cell or a room.
rate_state_and_logs_hold_no_identity(Config) ->
    Sub = new_sub(),
    {200, _, BodyA} = locate_as(Sub, ?BODY_A),
    {409, _, _} = locate_as(Sub, ?BODY_FAR),
    [_ | _] = [locate_as(Sub, ?BODY_A) || _ <- lists:seq(1, 4)],
    geo_rate ! sweep,
    _ = sys:get_state(geo_rate),
    timer:sleep(300),
    Status = lists:flatten(io_lib:format("~0p", [sys:get_status(geo_rate)])),
    Texts = [Status | texts(events_since(Config))],
    lists:foreach(
        fun(T) ->
            nomatch = string:find(T, binary_to_list(Sub)),
            nomatch = re_find(T, "u[0-9a-f]{32}"),
            nomatch = re_find(T, "r_[a-z2-7]{26}"),
            nomatch = re_find(T, "u4pru|gcpvj|u4r2h"),
            nomatch = string:find(T, binary_to_list(room_of(BodyA))),
            nomatch = string:find(T, "chaterl.localhost"),
            lists:foreach(fun(Needle) -> nomatch = string:find(T, Needle) end, needles())
        end,
        Texts
    ),
    %% the rate_summary of that sweep was logged, with integers only
    true = lists:any(fun(T) -> string:find(T, "rate_summary") =/= nomatch end, Texts),
    %% the table rows hold neither the subject nor its JID
    Rows = term_to_binary(ets:tab2list(geo_rate)),
    nomatch = binary:match(Rows, Sub),
    nomatch = binary:match(Rows, <<"chaterl.localhost">>).

%%% logger handler -----------------------------------------------------------------------

log(Event, _Config) ->
    geo_fake_mim:log_event(Event).

%%% Assertions on captured events ----------------------------------------------------------

events_since(Config) ->
    lists:nthtail(?config(log_mark, Config), geo_fake_mim:log_events()).

%% Exactly one locate_crashed event, no proc_lib crash report, no Cowboy crash line.
one_crash(Config) ->
    Events = events_since(Config),
    [Report] = [R || #{msg := {report, #{event := locate_crashed} = R}} <- Events],
    [] = [E || #{msg := {report, #{label := {proc_lib, crash}}}} = E <- Events],
    lists:foreach(
        fun(T) -> nomatch = string:find(T, "had its request process") end, texts(Events)
    ),
    [class, event, reason, where] = lists:sort(maps:keys(Report)),
    Report.

no_leak(Config) ->
    Texts = texts(events_since(Config)),
    lists:foreach(
        fun(Needle) ->
            lists:foreach(fun(Text) -> nomatch = string:find(Text, Needle) end, Texts)
        end,
        needles()
    ).

%% Every representation of every sentinel, plus the raw bodies that were sent.
needles() ->
    Floats = [list_to_float(S) || S <- ?SENTINELS],
    Reprs = lists:append([
        [
            float_to_list(F, [short]),
            lists:flatten(io_lib:format("~p", [F])),
            lists:flatten(io_lib:format("~w", [F]))
        ]
     || F <- Floats
    ]),
    Bodies = [binary_to_list(B) || B <- geo_fake_mim:secrets()],
    lists:usort(?SENTINELS ++ Reprs ++ Bodies).

texts(Events) ->
    lists:flatmap(
        fun(E) ->
            [
                lists:flatten(io_lib:format("~0p", [E])),
                lists:flatten(io_lib:format("~ts", [logger_formatter:format(E, #{})]))
            ]
        end,
        Events
    ).

is_locate(Name) when is_atom(Name) -> lists:prefix("locate_", atom_to_list(Name));
is_locate(_) -> false.

%%% Helpers ------------------------------------------------------------------------------

hosts() ->
    os:getenv("GEO_CT_MONGO_HOSTS", "127.0.0.1:27018").

reachable(Hosts) ->
    [Host, PortStr | _] = string:split(Hosts, ":"),
    case gen_tcp:connect(Host, list_to_integer(PortStr), [], 2000) of
        {ok, Socket} ->
            gen_tcp:close(Socket),
            true;
        {error, _} ->
            false
    end.

%% No reconciliation sweep on its own unless a case asks for one (ADR-022).
start_app(Hosts, FakePort) ->
    start_app(Hosts, FakePort, 3600000).

start_app(Hosts, FakePort, ReconcileDelay) ->
    start_app(Hosts, FakePort, ReconcileDelay, []).

%% Extra overrides the defaults below. Outside the rate group the limits are generous (most cases
%% reuse one identity or one IP many times); the jump check is never switched off (ADR-026), so a
%% case in which one identity jumps far must use a fresh subject per case.
start_app(Hosts, FakePort, ReconcileDelay, Extra) ->
    %% Load first: the values in the app file would overwrite settings made before the first load.
    _ = application:load(geo_service),
    Base = [
        {http_ip, "127.0.0.1"},
        {http_port, "0"},
        {mongo_hosts, Hosts},
        {mongo_db, ?DB},
        {mongo_replica_set, ""},
        {mongo_user, ""},
        {mongo_password, ""},
        {mongo_auth_source, ""},
        {mongo_tls, ""},
        {mongo_tls_ca_file, ""},
        {mongo_pool_size, ""},
        {jwt_secret, ?JWT_SECRET},
        {room_name_secret, geo_test_rooms:key_string()},
        {xmpp_domain, ?DOMAIN},
        {xmpp_room_owner, "nearby-rooms"},
        {mim_admin_url, "http://127.0.0.1:" ++ integer_to_list(FakePort) ++ "/api/graphql"},
        {mim_admin_user, ?ADMIN_USER},
        {mim_admin_password, ?ADMIN_PASSWORD},
        {reconcile_start_delay_ms, ReconcileDelay},
        %% No expiry tick, no periodic sweep: the existing cases keep their exact call sequences.
        {membership_expiry_ms, 604800000},
        {membership_expiry_tick_ms, 3600000},
        {reconcile_sweep_interval_ms, 86400000},
        %% The janitor never ticks on its own here; the janitor group calls run_now/1.
        {room_janitor_interval_ms, 86400000},
        {rate_locate, {1000000, 1}},
        {rate_session, {1000000, 1}},
        {rate_renew, {1000000, 1}},
        %% The defaults again, so a group's jump settings never carry into later cases.
        {jump_max_speed_mps, 100},
        {jump_reset_after_ms, 3600000},
        {trusted_proxies, ""}
    ],
    lists:foreach(
        fun({K, V}) -> application:set_env(geo_service, K, V) end,
        lists:ukeymerge(1, lists:ukeysort(1, Extra), lists:ukeysort(1, Base))
    ),
    {ok, _} = application:ensure_all_started(geo_service),
    ok.

expected_auth() ->
    Basic = base64:encode(<<?ADMIN_USER, ":", ?ADMIN_PASSWORD>>),
    <<"Basic ", Basic/binary>>.

%% The admin operations the fake saw, in order.
ops() ->
    [Op || #{op := Op} <- geo_fake_mim:calls()].

re_find(Text, Pattern) ->
    case re:run(Text, Pattern, [{capture, none}]) of
        match -> match;
        nomatch -> nomatch
    end.

wait_ready(Timeout) when Timeout =< 0 ->
    ct:fail(mongo_not_ready);
wait_ready(Timeout) ->
    case geo_mongo:ready() of
        true ->
            ok;
        false ->
            timer:sleep(200),
            wait_ready(Timeout - 200)
    end.

run_command(Command) ->
    mongoc:transaction(
        geo_mongo_topology,
        fun(#{pool := Worker}) -> mc_worker_api:command(Worker, Command) end,
        #{},
        10000
    ).

%% Skipped while Mongo is down on purpose (the mongo_down group).
delete_all_rooms() ->
    case geo_mongo:ready() of
        true ->
            {true, _} = run_command(#{
                <<"delete">> => <<"rooms">>,
                <<"deletes">> => [#{<<"q">> => #{}, <<"limit">> => 0}]
            }),
            ok;
        false ->
            ok
    end.

count_rooms() ->
    {true, #{<<"n">> := N}} = run_command(#{<<"count">> => <<"rooms">>}),
    N.

new_sub() ->
    <<"u", (string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(16))))/binary>>.

token() ->
    token_for(new_sub()).

token_for(Sub) ->
    {Token, _} = geo_auth:issue(Sub, <<?JWT_SECRET>>, erlang:system_time(second)),
    Token.

auth(Token) -> {"authorization", <<"Bearer ", Token/binary>>}.

b64(Bin) -> base64:encode(Bin, #{mode => urlsafe, padding => false}).

%% Sentinel A plus extra members.
body_with(Extra) ->
    <<"{\"lat\":", ?A_LAT, ",\"lng\":", ?A_LNG, ",", Extra/binary, "}">>.

%% Bodies that carry a sentinel are scanned for in the captured logs (see needles/0).
remember_body(IoBody) ->
    Body = iolist_to_binary(IoBody),
    case lists:any(fun(S) -> binary:match(Body, list_to_binary(S)) =/= nomatch end, ?SENTINELS) of
        true -> geo_fake_mim:put_secret(Body);
        false -> ok
    end.

%% An authenticated, well-formed locate request.
locate(Body) ->
    remember_body(Body),
    geo_ct_http:request(
        "POST",
        "/api/locate",
        [
            auth(token()),
            {"content-type", "application/json"},
            {"content-length", integer_to_list(byte_size(Body))}
        ],
        Body
    ).

report_body(RoomId, MessageId, Reason) ->
    iolist_to_binary(
        json:encode(#{
            <<"room_jid">> => <<RoomId/binary, "@muc.chaterl.localhost">>,
            <<"message_id">> => MessageId,
            <<"reason">> => Reason
        })
    ).

report(Token, Body) ->
    geo_ct_http:request(
        "POST",
        "/api/report",
        [
            auth(Token),
            {"content-type", "application/json"},
            {"content-length", integer_to_list(byte_size(Body))}
        ],
        Body
    ).

places(Body) -> places(token(), Body).

places(Token, Body) ->
    geo_ct_http:request(
        "POST",
        "/api/places",
        [
            auth(Token),
            {"content-type", "application/json"},
            {"content-length", integer_to_list(byte_size(Body))}
        ],
        Body
    ).

%% An authenticated locate as a known subject.
locate_as(Sub, Body) ->
    remember_body(Body),
    geo_ct_http:request(
        "POST",
        "/api/locate",
        [
            auth(token_for(Sub)),
            {"content-type", "application/json"},
            {"content-length", integer_to_list(byte_size(Body))}
        ],
        Body
    ).

printed(Term) ->
    lists:flatten(io_lib:format("~0p", [Term])).
