%% POST /api/session and POST /api/session/renew end to end: the real application, a real MongoDB (database chaterl_ct only)
%% and a fake MongooseIM admin API (geo_fake_mim). The suite is skipped, loudly, when Mongo is
%% not reachable at GEO_CT_MONGO_HOSTS (default 127.0.0.1:27018).
-module(geo_session_SUITE).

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
    create_201/1,
    duplicate_case_insensitive_409/1,
    reserved_409/1,
    concurrent_same_nickname/1,
    validation/1,
    xmpp_unavailable_rolls_back/1,
    xmpp_slow_times_out/1,
    xmpp_unauthorized_500/1,
    xmpp_exists_500_no_remove/1,
    xmpp_full_503_no_remove/1,
    mongo_unavailable_503/1,
    renew_200/1,
    renew_wrong_password_401/1,
    renew_unknown_localpart_401/1,
    renew_malformed_401/1,
    renew_deleted_profile_401/1,
    renew_account_missing_401/1,
    renew_validation/1,
    renew_xmpp_unavailable_503/1,
    renew_xmpp_slow_503/1,
    renew_xmpp_unauthorized_500/1,
    renew_garbage_500/1,
    renew_crash_is_sanitised/1,
    session_crash_is_sanitised/1,
    renew_mongo_unavailable_503/1,
    session_bucket_429/1,
    session_429_does_not_read_the_body/1,
    renew_has_its_own_bucket/1,
    method_405_costs_no_token/1,
    xff_ignored_without_trusted_proxies/1,
    xff_used_behind_a_trusted_proxy/1,
    xff_garbage_stops_at_the_proxy/1,
    rate_summary_holds_counts_only/1,
    slow_register_orphan_is_removed_later/1,
    outage_rollback_finds_no_account/1,
    logs_contain_no_secrets/1
]).
%% logger handler callback
-export([log/2]).

-define(DB, "chaterl_ct").
-define(JWT_SECRET, "ct-jwt-secret-0123456789-abcdefghijklmnop").
-define(ADMIN_USER, "admin").
-define(ADMIN_PASSWORD, "ct-admin-password").
-define(DOMAIN, "chaterl.localhost").
-define(HANDLER, geo_session_ct_capture).

all() ->
    [
        create_201,
        duplicate_case_insensitive_409,
        reserved_409,
        concurrent_same_nickname,
        validation,
        xmpp_unavailable_rolls_back,
        xmpp_slow_times_out,
        xmpp_unauthorized_500,
        xmpp_exists_500_no_remove,
        xmpp_full_503_no_remove,
        renew_200,
        renew_wrong_password_401,
        renew_unknown_localpart_401,
        renew_malformed_401,
        renew_deleted_profile_401,
        renew_account_missing_401,
        renew_validation,
        renew_xmpp_unavailable_503,
        renew_xmpp_slow_503,
        renew_xmpp_unauthorized_500,
        renew_garbage_500,
        renew_crash_is_sanitised,
        session_crash_is_sanitised,
        {group, mongo_down},
        {group, rate},
        {group, orphan},
        logs_contain_no_secrets
    ].

groups() ->
    [
        {mongo_down, [], [mongo_unavailable_503, renew_mongo_unavailable_503]},
        {rate, [], [
            session_bucket_429,
            session_429_does_not_read_the_body,
            renew_has_its_own_bucket,
            method_405_costs_no_token,
            xff_ignored_without_trusted_proxies,
            xff_used_behind_a_trusted_proxy,
            xff_garbage_stops_at_the_proxy,
            rate_summary_holds_counts_only
        ]},
        %% Delayed removal of sign-up orphan accounts (ADR-027, slice 4c-2).
        {orphan, [], [
            slow_register_orphan_is_removed_later,
            outage_rollback_finds_no_account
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
            %% The profiles indexes, as in infra/mongo/init-indexes.js (geo_mongo_SUITE has the
            %% drift guard for that file).
            {true, #{<<"ok">> := Ok}} = run_command(#{
                <<"createIndexes">> => <<"profiles">>,
                <<"indexes">> => [
                    #{
                        <<"key">> => #{<<"nickname">> => 1},
                        <<"name">> => <<"nickname_unique_ci">>,
                        <<"unique">> => true,
                        <<"collation">> => #{<<"locale">> => <<"en">>, <<"strength">> => 2}
                    },
                    #{
                        <<"key">> => #{<<"expiresAt">> => 1},
                        <<"name">> => <<"expiresAt_ttl">>,
                        <<"expireAfterSeconds">> => 0
                    }
                ]
            }),
            true = (Ok == 1),
            %% info level so that session_created events are captured too.
            Level = maps:get(level, logger:get_primary_config()),
            ok = logger:set_primary_config(level, info),
            ok = logger:add_handler(?HANDLER, ?MODULE, #{}),
            Prefix = "Ct" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(3))),
            [{fake_port, FakePort}, {prefix, Prefix}, {old_level, Level} | Config]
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

init_per_group(mongo_down, Config) ->
    application:stop(geo_service),
    start_app("127.0.0.1:1", ?config(fake_port, Config)),
    Config;
init_per_group(rate, Config) ->
    %% Small buckets: session 3 per minute, renew 2 per minute (ADR-026).
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config), [
        {rate_session, {3, 60000}}, {rate_renew, {2, 60000}}
    ]),
    wait_ready(15000),
    Config;
init_per_group(orphan, Config) ->
    %% First retry 3 s after the rollback (the fake's slow register commits 2 s after the 5 s client
    %% timeout), then 0.3 s more.
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config), [{account_cleanup_delays_ms, [3000, 300]}]),
    wait_ready(15000),
    Config.

end_per_group(Group, Config) when Group =:= mongo_down; Group =:= rate; Group =:= orphan ->
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config)),
    wait_ready(15000),
    ok.

init_per_testcase(Case, Config) ->
    %% Every rate case starts with empty buckets (a geo_rate restart empties the table).
    case lists:member(Case, rate_cases()) of
        true -> ok = reset_rate();
        false -> ok
    end,
    geo_fake_mim:set_mode(ok),
    geo_fake_mim:reset(),
    delete_all_profiles(),
    [{log_mark, length(geo_fake_mim:log_events())} | Config].

%% meck is node-global: always unload, whatever the case did.
end_per_testcase(_Case, _Config) ->
    catch meck:unload(),
    geo_fake_mim:set_mode(ok),
    delete_all_profiles(),
    ok.

rate_cases() ->
    [
        session_bucket_429,
        session_429_does_not_read_the_body,
        renew_has_its_own_bucket,
        method_405_costs_no_token,
        xff_ignored_without_trusted_proxies,
        xff_used_behind_a_trusted_proxy,
        xff_garbage_stops_at_the_proxy,
        rate_summary_holds_counts_only
    ].

reset_rate() ->
    ok = supervisor:terminate_child(geo_service_sup, geo_rate),
    {ok, _} = supervisor:restart_child(geo_service_sup, geo_rate),
    ok.

%%% Cases --------------------------------------------------------------------------------

create_201(Config) ->
    Nick = nick(Config, "a"),
    {201, Headers, Body} = post_json(#{<<"nickname">> => Nick}),
    "application/json" = binary_to_list(maps:get(<<"content-type">>, Headers)),
    <<"no-store">> = maps:get(<<"cache-control">>, Headers),
    Decoded = json:decode(Body),
    [
        <<"expires_in">>,
        <<"jid">>,
        <<"nickname">>,
        <<"token">>,
        <<"token_type">>,
        <<"xmpp_password">>
    ] =
        lists:sort(maps:keys(Decoded)),
    #{
        <<"nickname">> := Nick,
        <<"jid">> := Jid,
        <<"xmpp_password">> := Password,
        <<"token">> := Token,
        <<"token_type">> := <<"Bearer">>,
        <<"expires_in">> := 3600
    } = Decoded,
    remember([Password, Token]),
    {ok, #{sub := Localpart}} = geo_auth:verify(Token, <<?JWT_SECRET>>, erlang:system_time(second)),
    {match, _} = re:run(Localpart, "^u[0-9a-f]{32}$"),
    Jid = <<Localpart/binary, "@", ?DOMAIN>>,
    {match, _} = re:run(Password, "^xp1_[A-Za-z0-9_-]{32}$"),
    %% The fake MongooseIM saw exactly one registration, with the generated values.
    [#{op := register, auth := Auth, vars := Vars}] = geo_fake_mim:calls(),
    ExpectedAuth = <<"Basic ", (base64:encode(<<?ADMIN_USER, ":", ?ADMIN_PASSWORD>>))/binary>>,
    ExpectedAuth = Auth,
    #{
        <<"domain">> := <<?DOMAIN>>,
        <<"username">> := Localpart,
        <<"password">> := Password
    } = Vars,
    %% The profile: exactly four fields, active, no expiry.
    {ok, Doc} = geo_mongo:find_one(<<"profiles">>, #{<<"_id">> => Localpart}, #{}),
    [<<"_id">>, <<"createdAt">>, <<"nickname">>, <<"state">>] = lists:sort(maps:keys(Doc)),
    <<"active">> = maps:get(<<"state">>, Doc),
    Nick = maps:get(<<"nickname">>, Doc),
    %% The token holds only the six claims and no nickname.
    [_, P, _] = binary:split(Token, <<".">>, [global]),
    Claims = json:decode(base64:decode(P, #{mode => urlsafe, padding => false})),
    [<<"aud">>, <<"exp">>, <<"iat">>, <<"iss">>, <<"jti">>, <<"sub">>] =
        lists:sort(maps:keys(Claims)).

duplicate_case_insensitive_409(Config) ->
    {201, _, Body} = post_json(#{<<"nickname">> => nick(Config, "Zed")}),
    remember_session(Body),
    {409, _, Conflict} = post_json(#{<<"nickname">> => nick(Config, "zed")}),
    #{<<"error">> := <<"nickname_taken">>} = json:decode(Conflict),
    1 = length(calls(register)),
    1 = count_profiles(Config).

reserved_409(_Config) ->
    {409, _, Body} = post_json(#{<<"nickname">> => <<"ADMIN">>}),
    #{<<"error">> := <<"nickname_taken">>} = json:decode(Body),
    [] = geo_fake_mim:calls(),
    0 = count_all_profiles().

concurrent_same_nickname(Config) ->
    Nick = nick(Config, "Race"),
    Self = self(),
    N = 10,
    lists:foreach(
        fun(I) ->
            spawn_link(fun() -> Self ! {result, I, post_json(#{<<"nickname">> => Nick})} end)
        end,
        lists:seq(1, N)
    ),
    Results = [
        receive
            {result, I, R} -> R
        after 30000 -> ct:fail({no_result, I})
        end
     || I <- lists:seq(1, N)
    ],
    Created = [Body || {201, _, Body} <- Results],
    1 = length(Created),
    9 = length([ok || {409, _, _} <- Results]),
    remember_session(hd(Created)),
    1 = count_profiles(Config),
    1 = length(calls(register)).

validation(Config) ->
    Json = [{"content-type", "application/json"}],
    %% Methods.
    lists:foreach(
        fun(Method) ->
            {405, H, B} = raw(Method, [{"content-length", "0"}], <<>>),
            <<"POST">> = maps:get(<<"allow">>, H),
            #{<<"error">> := <<"method_not_allowed">>} = json:decode(B)
        end,
        ["GET", "PUT"]
    ),
    %% Content types.
    Body = <<"{\"nickname\":\"abc\"}">>,
    {415, _, B415} = raw("POST", [{"content-length", integer_to_list(byte_size(Body))}], Body),
    #{<<"error">> := <<"unsupported_media_type">>} = json:decode(B415),
    lists:foreach(
        fun(Type) ->
            Headers = [
                {"content-type", Type}, {"content-length", integer_to_list(byte_size(Body))}
            ],
            {415, _, _} = raw("POST", Headers, Body)
        end,
        ["text/plain", "application/json; charset=latin1", "application/x-www-form-urlencoded"]
    ),
    %% Size cap: by content-length and chunked.
    Big = binary:copy(<<"a">>, 1025),
    {413, _, BigBody} = raw("POST", Json ++ [{"content-length", "1025"}], Big),
    #{<<"error">> := <<"payload_too_large">>} = json:decode(BigBody),
    {413, _, ChunkedBody} = raw("POST", Json ++ [{"transfer-encoding", "chunked"}], chunked(Big)),
    #{<<"error">> := <<"payload_too_large">>} = json:decode(ChunkedBody),
    %% JSON.
    lists:foreach(
        fun(Bad) ->
            {400, _, B} = raw(
                "POST", Json ++ [{"content-length", integer_to_list(byte_size(Bad))}], Bad
            ),
            #{<<"error">> := <<"invalid_json">>} = json:decode(B)
        end,
        [<<>>, <<"{bad">>, <<"[]">>, <<"\"x\"">>, <<"null">>]
    ),
    %% Shape.
    lists:foreach(
        fun(Bad) ->
            {400, _, B} = post_raw(Bad),
            #{<<"error">> := <<"invalid_request">>} = json:decode(B)
        end,
        [
            <<"{\"nickname\":\"abc\",\"x\":1}">>,
            <<"{\"nickname\":5}">>,
            <<"{\"nickname\":null}">>,
            <<"{}">>,
            <<"{\"nick\":\"abc\"}">>
        ]
    ),
    %% Rules.
    {400, _, BNick} = post_json(#{<<"nickname">> => <<"a b">>}),
    #{<<"error">> := <<"invalid_nickname">>} = json:decode(BNick),
    {400, _, _} = post_json(#{<<"nickname">> => <<"a">>}),
    {400, _, _} = post_json(#{<<"nickname">> => nick(Config, "<script>")}),
    %% None of it reached MongooseIM or Mongo.
    [] = geo_fake_mim:calls(),
    0 = count_all_profiles().

xmpp_unavailable_rolls_back(Config) ->
    Nick = nick(Config, "Down"),
    geo_fake_mim:set_mode(http503),
    {503, H, B} = post_json(#{<<"nickname">> => Nick}),
    <<"5">> = maps:get(<<"retry-after">>, H),
    #{<<"error">> := <<"service_unavailable">>} = json:decode(B),
    0 = count_all_profiles(),
    %% The failed registration was followed by a best-effort removal.
    [register, remove] = [Op || #{op := Op} <- geo_fake_mim:calls()],
    geo_fake_mim:set_mode(ok),
    {201, _, Ok} = post_json(#{<<"nickname">> => Nick}),
    remember_session(Ok),
    %% A closed port (nothing listening) is the same.
    Nick2 = nick(Config, "Closed"),
    Port = geo_fake_mim:port(),
    geo_fake_mim:stop_listener(),
    {503, H2, _} = post_json(#{<<"nickname">> => Nick2}),
    <<"5">> = maps:get(<<"retry-after">>, H2),
    1 = count_all_profiles(),
    {ok, _} = geo_fake_mim:start_listener(Port),
    {201, _, Ok2} = post_json(#{<<"nickname">> => Nick2}),
    remember_session(Ok2).

xmpp_slow_times_out(Config) ->
    geo_fake_mim:set_mode(slow),
    {Micros, {503, _, _}} =
        timer:tc(fun() -> post_json(#{<<"nickname">> => nick(Config, "Slow")}) end),
    true = Micros < 6500000,
    0 = count_all_profiles().

xmpp_unauthorized_500(Config) ->
    geo_fake_mim:set_mode(unauthorized),
    {500, _, B} = post_json(#{<<"nickname">> => nick(Config, "Unauth")}),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    0 = count_all_profiles(),
    timer:sleep(200),
    1 = length([E || E <- geo_fake_mim:log_events(), is_unauthorized_event(E)]).

xmpp_full_503_no_remove(Config) ->
    %% The account limit was reached (ADR-035): a 503, nothing to remove, one warning for the operator.
    geo_fake_mim:set_mode(full),
    {503, _, B} = post_json(#{<<"nickname">> => nick(Config, "Full")}),
    #{<<"error">> := <<"service_unavailable">>} = json:decode(B),
    0 = count_all_profiles(),
    [register] = [Op || #{op := Op} <- geo_fake_mim:calls()],
    timer:sleep(200),
    1 = length([E || E <- geo_fake_mim:log_events(), is_limit_event(E)]).

xmpp_exists_500_no_remove(Config) ->
    geo_fake_mim:set_mode(exists),
    {500, _, B} = post_json(#{<<"nickname">> => nick(Config, "Exists")}),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    0 = count_all_profiles(),
    %% Never remove an account that already existed.
    [register] = [Op || #{op := Op} <- geo_fake_mim:calls()].

%% A register slower than the client timeout: the rollback removal runs first and finds nothing,
%% the late registration commits, and the delayed removal deletes the orphan (slice 4c-2).
slow_register_orphan_is_removed_later(Config) ->
    %% The fake keeps accounts of earlier cases: compare with the count at the start.
    N0 = geo_fake_mim:account_count(),
    geo_fake_mim:set_mode(slow),
    {503, _, _} = post_json(#{<<"nickname">> => nick(Config, "Orphan")}),
    0 = count_all_profiles(),
    %% The late registration commits about 2 s after the 503: an orphan account exists.
    ok = wait_until(fun() -> geo_fake_mim:account_count() =:= N0 + 1 end, 4000),
    geo_fake_mim:set_mode(ok),
    %% The delayed attempt removes it.
    ok = wait_until(fun() -> geo_fake_mim:account_count() =:= N0 end, 6000),
    [register, remove, remove] = [Op || #{op := Op} <- geo_fake_mim:calls()],
    Events = reports_since(Config),
    [#{step := register, reason := unavailable, remove := not_found}] =
        [R || #{event := session_rollback} = R <- Events],
    ok = wait_until(
        fun() ->
            [removed] =:=
                [Res || #{event := account_cleanup, result := Res} <- reports_since(Config)]
        end,
        2000
    ),
    no_identifiers(Config).

%% An outage: the rollback removal fails too, nothing was ever registered, and both delayed
%% attempts find no account ("absent").
outage_rollback_finds_no_account(Config) ->
    N0 = geo_fake_mim:account_count(),
    geo_fake_mim:set_mode(http503),
    {503, _, _} = post_json(#{<<"nickname">> => nick(Config, "Outage")}),
    geo_fake_mim:set_mode(ok),
    [#{step := register, reason := unavailable, remove := unavailable}] =
        [R || #{event := session_rollback} = R <- reports_since(Config)],
    ok = wait_until(
        fun() ->
            [absent] =:=
                [Res || #{event := account_cleanup, result := Res} <- reports_since(Config)]
        end,
        6000
    ),
    [register, remove, remove, remove] = [Op || #{op := Op} <- geo_fake_mim:calls()],
    N0 = geo_fake_mim:account_count(),
    no_identifiers(Config).

reports_since(Config) ->
    Events = lists:nthtail(?config(log_mark, Config), geo_fake_mim:log_events()),
    [R || #{msg := {report, R}} <- Events].

%% Neither event names the account.
no_identifiers(Config) ->
    Text = lists:flatten(io_lib:format("~p", [reports_since(Config)])),
    nomatch = re:run(Text, "u[0-9a-f]{32}"),
    ok.

wait_until(Fun, Timeout) when Timeout =< 0 ->
    case Fun() of
        true -> ok;
        false -> timeout
    end;
wait_until(Fun, Timeout) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(100),
            wait_until(Fun, Timeout - 100)
    end.

mongo_unavailable_503(Config) ->
    {503, H, B} = post_json(#{<<"nickname">> => nick(Config, "NoMongo")}),
    <<"5">> = maps:get(<<"retry-after">>, H),
    #{<<"error">> := <<"service_unavailable">>} = json:decode(B),
    [] = geo_fake_mim:calls().

%%% Renew --------------------------------------------------------------------------------

-define(RENEW_PATH, "/api/session/renew").
-define(WRONG_BODY,
    <<"{\"error\":\"invalid_credentials\",\"message\":\"These credentials are not valid.\"}">>
).

renew_200(Config) ->
    Nick = nick(Config, "Rn"),
    {Jid, Password, _Token0} = create_session(Nick),
    geo_fake_mim:reset(),
    {200, Headers, Body} = renew_json(Jid, Password),
    "application/json" = binary_to_list(maps:get(<<"content-type">>, Headers)),
    <<"no-store">> = maps:get(<<"cache-control">>, Headers),
    %% Exactly the four keys, in this order.
    {match, _} = re:run(
        Body,
        "^\\{\"nickname\":\"[^\"]+\",\"token\":\"[^\"]+\",\"token_type\":\"Bearer\",\"expires_in\":3600\\}$"
    ),
    #{<<"nickname">> := Nick, <<"token">> := Token, <<"token_type">> := <<"Bearer">>} =
        Decoded = json:decode(Body),
    4 = map_size(Decoded),
    remember([Token]),
    {ok, #{sub := Localpart, iat := Iat, exp := Exp}} =
        geo_auth:verify(Token, <<?JWT_SECRET>>, erlang:system_time(second)),
    3600 = Exp - Iat,
    Jid = <<Localpart/binary, "@", ?DOMAIN>>,
    [#{op := check, auth := Auth, vars := #{<<"user">> := Jid, <<"password">> := Password}}] =
        geo_fake_mim:calls(),
    Auth = <<"Basic ", (base64:encode(<<?ADMIN_USER, ":", ?ADMIN_PASSWORD>>))/binary>>,
    %% The renewed token is accepted by /api/locate.
    LocateBody = <<"{\"lat\":0.5,\"lng\":0.5}">>,
    {200, _, LocateResp} = raw_to(
        "/api/locate",
        "POST",
        [
            {"content-type", "application/json"},
            {"authorization", "Bearer " ++ binary_to_list(Token)},
            {"content-length", integer_to_list(byte_size(LocateBody))}
        ],
        LocateBody
    ),
    #{<<"room_jid">> := _} = json:decode(LocateResp).

renew_wrong_password_401(Config) ->
    {Jid, _Password, _} = create_session(nick(Config, "Wp")),
    geo_fake_mim:reset(),
    Wrong = geo_session:new_password(),
    remember([Wrong]),
    {401, H, ?WRONG_BODY} = renew_json(Jid, Wrong),
    <<"no-store">> = maps:get(<<"cache-control">>, H),
    error = maps:find(<<"www-authenticate">>, H),
    1 = length(calls(check)).

renew_unknown_localpart_401(_Config) ->
    Jid = <<(geo_session:new_localpart())/binary, "@", ?DOMAIN>>,
    Password = geo_session:new_password(),
    remember([Password]),
    {401, _, ?WRONG_BODY} = renew_json(Jid, Password),
    [] = geo_fake_mim:calls().

renew_malformed_401(Config) ->
    {Jid, Password, _} = create_session(nick(Config, "Mf")),
    geo_fake_mim:reset(),
    Local = geo_session:new_localpart(),
    Bad = [
        {<<"alice@", ?DOMAIN>>, Password},
        {<<Local/binary, "@other.example">>, Password},
        {Jid, <<"not-an-xmpp-password">>},
        {Jid, <<"xp1_short">>},
        {string:uppercase(Jid), Password}
    ],
    lists:foreach(fun({J, P}) -> {401, _, ?WRONG_BODY} = renew_json(J, P) end, Bad),
    [] = geo_fake_mim:calls().

renew_deleted_profile_401(Config) ->
    {Jid, Password, _} = create_session(nick(Config, "Del")),
    [Localpart, _] = binary:split(Jid, <<"@">>),
    ok = geo_store:delete_profile(Localpart),
    geo_fake_mim:reset(),
    {401, _, ?WRONG_BODY} = renew_json(Jid, Password),
    [] = geo_fake_mim:calls().

renew_account_missing_401(Config) ->
    {Jid, Password, _} = create_session(nick(Config, "Gone")),
    ok = geo_fake_mim:forget_user(Jid),
    geo_fake_mim:reset(),
    {401, _, ?WRONG_BODY} = renew_json(Jid, Password),
    1 = length(calls(check)).

renew_validation(_Config) ->
    Json = [{"content-type", "application/json"}],
    Path = ?RENEW_PATH,
    lists:foreach(
        fun(Method) ->
            {405, H, B} = raw_to(Path, Method, [{"content-length", "0"}], <<>>),
            <<"POST">> = maps:get(<<"allow">>, H),
            <<"no-store">> = maps:get(<<"cache-control">>, H),
            #{<<"error">> := <<"method_not_allowed">>} = json:decode(B)
        end,
        ["GET", "PUT", "DELETE"]
    ),
    Body = <<"{\"jid\":\"a\",\"xmpp_password\":\"b\"}">>,
    Len = [{"content-length", integer_to_list(byte_size(Body))}],
    {415, _, B415} = raw_to(Path, "POST", Len, Body),
    #{<<"error">> := <<"unsupported_media_type">>} = json:decode(B415),
    {415, _, _} = raw_to(Path, "POST", [{"content-type", "text/plain"} | Len], Body),
    Big = binary:copy(<<"a">>, 1025),
    {413, _, B413} = raw_to(Path, "POST", Json ++ [{"content-length", "1025"}], Big),
    #{<<"error">> := <<"payload_too_large">>} = json:decode(B413),
    {400, _, BJ} = raw_to(Path, "POST", Json ++ [{"content-length", "4"}], <<"nope">>),
    #{<<"error">> := <<"invalid_json">>} = json:decode(BJ),
    lists:foreach(
        fun(Bad) ->
            {400, _, B} = renew_raw(Bad),
            #{<<"error">> := <<"invalid_request">>} = json:decode(B)
        end,
        [
            <<"{\"jid\":\"a\"}">>,
            <<"{\"xmpp_password\":\"a\"}">>,
            <<"{\"jid\":\"a\",\"xmpp_password\":\"b\",\"x\":1}">>,
            <<"{\"jid\":1,\"xmpp_password\":2}">>,
            <<"{\"jid\":null,\"xmpp_password\":\"b\"}">>,
            <<"{}">>
        ]
    ),
    %% Cowboy routes exact segments: a longer path is the catch-all 404.
    {404, _, _} = raw_to(Path ++ "/x", "POST", Json ++ [{"content-length", "2"}], <<"{}">>),
    [] = geo_fake_mim:calls().

renew_xmpp_unavailable_503(Config) ->
    {Jid, Password, _} = create_session(nick(Config, "U503")),
    geo_fake_mim:set_mode(http503),
    {503, H, B} = renew_json(Jid, Password),
    <<"5">> = maps:get(<<"retry-after">>, H),
    <<"no-store">> = maps:get(<<"cache-control">>, H),
    #{<<"error">> := <<"service_unavailable">>} = json:decode(B).

renew_xmpp_slow_503(Config) ->
    {Jid, Password, _} = create_session(nick(Config, "Slw")),
    geo_fake_mim:set_mode(slow_check),
    {Micros, {503, H, _}} = timer:tc(fun() -> renew_json(Jid, Password) end),
    true = Micros < 6500000,
    <<"5">> = maps:get(<<"retry-after">>, H).

renew_xmpp_unauthorized_500(Config) ->
    {Jid, Password, _} = create_session(nick(Config, "U401")),
    geo_fake_mim:set_mode(unauthorized),
    {500, _, B} = renew_json(Jid, Password),
    #{<<"error">> := <<"internal_error">>} = json:decode(B).

renew_garbage_500(Config) ->
    {Jid, Password, _} = create_session(nick(Config, "Grb")),
    geo_fake_mim:set_mode(garbage),
    {500, _, B} = renew_json(Jid, Password),
    #{<<"error">> := <<"internal_error">>} = json:decode(B).

renew_mongo_unavailable_503(_Config) ->
    Jid = <<(geo_session:new_localpart())/binary, "@", ?DOMAIN>>,
    {503, H, B} = renew_json(Jid, geo_session:new_password()),
    <<"5">> = maps:get(<<"retry-after">>, H),
    #{<<"error">> := <<"service_unavailable">>} = json:decode(B),
    [] = geo_fake_mim:calls().

%% The crash happens after the body is decoded and its reason carries the password. The
%% handler answers 500 and logs only the sanitised summary.
renew_crash_is_sanitised(Config) ->
    {Jid, Password, _} = create_session(nick(Config, "Crash")),
    ok = meck:new(geo_session, [passthrough]),
    ok = meck:expect(geo_session, renew, fun(_J, P, _C) ->
        meck:exception(error, {badmatch, P})
    end),
    {500, _, B} = renew_json(Jid, Password),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    timer:sleep(300),
    Events = lists:nthtail(?config(log_mark, Config), geo_fake_mim:log_events()),
    [Report] = [R || #{msg := {report, #{event := renew_crashed} = R}} <- Events],
    [class, event, reason, where] = lists:sort(maps:keys(Report)),
    #{class := error, reason := badmatch, where := Where} = Report,
    true = lists:all(
        fun({M, F, A, _}) -> is_atom(M) andalso is_atom(F) andalso is_integer(A) end, Where
    ),
    [] = [E || #{msg := {report, #{label := {proc_lib, crash}}}} = E <- Events],
    Texts = [lists:flatten(io_lib:format("~0p", [E])) || E <- Events],
    lists:foreach(fun(T) -> nomatch = string:find(T, "had its request process") end, Texts),
    lists:foreach(fun(T) -> nomatch = string:find(T, binary_to_list(Password)) end, Texts).

%% Same guarantee for POST /api/session: a crash after decoding whose reason carries a freshly
%% generated password answers 500 and logs only the sanitised summary.
session_crash_is_sanitised(Config) ->
    Password = geo_session:new_password(),
    remember([Password]),
    ok = meck:new(geo_session, [passthrough]),
    ok = meck:expect(geo_session, create, fun(_N, _C) ->
        meck:exception(error, {badmatch, Password})
    end),
    {500, _, B} = post_json(#{<<"nickname">> => nick(Config, "Crash")}),
    #{<<"error">> := <<"internal_error">>} = json:decode(B),
    1 = meck:num_calls(geo_session, create, '_'),
    timer:sleep(300),
    Events = lists:nthtail(?config(log_mark, Config), geo_fake_mim:log_events()),
    [Report] = [R || #{msg := {report, #{event := session_crashed} = R}} <- Events],
    [class, event, reason, where] = lists:sort(maps:keys(Report)),
    #{class := error, reason := badmatch, where := Where} = Report,
    true = lists:all(
        fun({M, F, A, _}) -> is_atom(M) andalso is_atom(F) andalso is_integer(A) end, Where
    ),
    [] = [E || #{msg := {report, #{label := {proc_lib, crash}}}} = E <- Events],
    Texts = [lists:flatten(io_lib:format("~0p", [E])) || E <- Events],
    lists:foreach(fun(T) -> nomatch = string:find(T, "had its request process") end, Texts),
    lists:foreach(fun(T) -> nomatch = string:find(T, binary_to_list(Password)) end, Texts).

%% Last: no captured log event contains a password, token or configured secret.
logs_contain_no_secrets(_Config) ->
    %% Control: the filter is live, so a secret logged on purpose comes out masked.
    logger:error("control ~s", [?ADMIN_PASSWORD]),
    timer:sleep(300),
    Events = geo_fake_mim:log_events(),
    Texts = lists:flatmap(
        fun(E) ->
            [
                lists:flatten(io_lib:format("~0p", [E])),
                lists:flatten(io_lib:format("~ts", [logger_formatter:format(E, #{})]))
            ]
        end,
        Events
    ),
    ct:pal("~b log events captured", [length(Events)]),
    Basic = binary_to_list(base64:encode(<<?ADMIN_USER, ":", ?ADMIN_PASSWORD>>)),
    Secrets =
        [binary_to_list(S) || S <- geo_fake_mim:secrets()] ++
            %% The fake's user_does_not_exist message echoes the password, as MongooseIM does.
            [?JWT_SECRET, ?ADMIN_PASSWORD, Basic, "does not exist"],
    true = length(Secrets) > 3,
    lists:foreach(
        fun(Secret) ->
            lists:foreach(
                fun(Text) -> nomatch = string:find(Text, Secret) end,
                Texts
            )
        end,
        Secrets
    ),
    %% Client addresses are never logged (ADR-026): not in any event of the whole suite.
    lists:foreach(
        fun(Text) ->
            nomatch = string:find(Text, "198.51.100."),
            nomatch = string:find(Text, "6.6.6.6"),
            nomatch = string:find(Text, "7.7.7.7")
        end,
        Texts
    ),
    true = lists:any(fun(T) -> string:find(T, "session_created") =/= nomatch end, Texts),
    true = lists:any(fun(T) -> string:find(T, "[REDACTED]") =/= nomatch end, Texts).

%%% Rate limits (ADR-026; the rate group: session {3, 60 s}, renew {2, 60 s}) ---------------

%% A request that fails validation still costs a token: the limit is on attempts.
session_bucket_429(_Config) ->
    Bad = <<"{\"nickname\":\"a\"}">>,
    Send = fun() -> raw("POST", json_headers(Bad), Bad) end,
    [{400, _, _} = Send() || _ <- lists:seq(1, 3)],
    {429, Headers, Body} = Send(),
    #{<<"error">> := <<"rate_limited">>, <<"message">> := <<"Too many requests. Try again later.">>} =
        json:decode(Body),
    <<"no-store">> = maps:get(<<"cache-control">>, Headers),
    <<"application/json">> = maps:get(<<"content-type">>, Headers),
    RetryAfter = binary_to_integer(maps:get(<<"retry-after">>, Headers)),
    true = RetryAfter >= 58 andalso RetryAfter =< 60,
    %% still limited, and a denied request costs nothing
    {429, _, _} = Send(),
    %% a valid request is limited too
    {429, _, _} = post_json(#{<<"nickname">> => <<"Valid_1">>}),
    %% no admin call and no profile for a limited request
    [] = geo_fake_mim:calls().

%% A 429 is answered without reading the body: a body the handler would have refused with 413
%% still gets the 429.
session_429_does_not_read_the_body(_Config) ->
    Small = <<"{}">>,
    [{400, _, _} = raw("POST", json_headers(Small), Small) || _ <- lists:seq(1, 3)],
    Big = binary:copy(<<"a">>, 2048),
    {429, _, B} = raw("POST", json_headers(Big), Big),
    #{<<"error">> := <<"rate_limited">>} = json:decode(B),
    %% and, below the limit, the same body is the 413 it always was
    ok = reset_rate(),
    {413, _, _} = raw("POST", json_headers(Big), Big).

renew_has_its_own_bucket(_Config) ->
    Bad = <<"{\"jid\":\"a\"}">>,
    Renew = fun() -> raw_to(?RENEW_PATH, "POST", json_headers(Bad), Bad) end,
    {400, _, _} = Renew(),
    {400, _, _} = Renew(),
    {429, Headers, Body} = Renew(),
    #{<<"error">> := <<"rate_limited">>} = json:decode(Body),
    RetryAfter = binary_to_integer(maps:get(<<"retry-after">>, Headers)),
    true = RetryAfter >= 58 andalso RetryAfter =< 60,
    %% the sign-up bucket is untouched
    {400, _, _} = raw("POST", json_headers(<<"{}">>), <<"{}">>).

method_405_costs_no_token(_Config) ->
    [{405, _, _} = raw("GET", [{"content-length", "0"}], <<>>) || _ <- lists:seq(1, 10)],
    [
        {405, _, _} = raw_to(?RENEW_PATH, "PUT", [{"content-length", "0"}], <<>>)
     || _ <- lists:seq(1, 10)
    ],
    {400, _, _} = raw("POST", json_headers(<<"{}">>), <<"{}">>),
    {400, _, _} = raw_to(?RENEW_PATH, "POST", json_headers(<<"{}">>), <<"{}">>).

%% trusted_proxies is empty: X-Forwarded-For is client-supplied and ignored.
xff_ignored_without_trusted_proxies(_Config) ->
    Body = <<"{}">>,
    Send = fun(Xff) -> raw("POST", [{"x-forwarded-for", Xff} | json_headers(Body)], Body) end,
    {400, _, _} = Send("198.51.100.1"),
    {400, _, _} = Send("198.51.100.1"),
    {400, _, _} = Send("198.51.100.1"),
    {429, _, _} = Send("198.51.100.1"),
    {429, _, _} = Send("198.51.100.2"),
    {429, _, _} = Send("6.6.6.6, 198.51.100.3").

xff_used_behind_a_trusted_proxy(Config) ->
    with_trusted_proxies("127.0.0.1/32", Config, fun() ->
        Body = <<"{}">>,
        Send = fun(Xff) -> raw("POST", [{"x-forwarded-for", Xff} | json_headers(Body)], Body) end,
        %% separate clients, separate buckets
        [{400, _, _} = Send("198.51.100.1") || _ <- lists:seq(1, 3)],
        {429, _, _} = Send("198.51.100.1"),
        {400, _, _} = Send("198.51.100.2"),
        %% only the right-most untrusted hop counts: a spoofed left entry changes nothing
        {429, _, _} = Send("6.6.6.6, 198.51.100.1"),
        {429, _, _} = Send("7.7.7.7, 198.51.100.1"),
        {400, _, _} = Send("6.6.6.6, 198.51.100.2"),
        %% a trusted hop is skipped
        {429, _, _} = Send("198.51.100.1, 127.0.0.1"),
        %% no header at all: the proxy itself is the client, its own bucket
        {400, _, _} = raw("POST", json_headers(Body), Body)
    end).

%% An unparsable right-most hop stops at the proxy: the client cannot pick its bucket with junk.
xff_garbage_stops_at_the_proxy(Config) ->
    with_trusted_proxies("127.0.0.1/32", Config, fun() ->
        Body = <<"{}">>,
        Send = fun(Xff) -> raw("POST", [{"x-forwarded-for", Xff} | json_headers(Body)], Body) end,
        [{400, _, _} = Send("198.51.100.1, junk") || _ <- lists:seq(1, 3)],
        %% all of those landed in the proxy's bucket, not in .1's
        {429, _, _} = Send("198.51.100.9, other-junk"),
        {429, _, _} = raw("POST", json_headers(Body), Body),
        {400, _, _} = Send("198.51.100.1")
    end).

%% The sweep logs one summary with integers only; no address, key or user in it.
rate_summary_holds_counts_only(_Config) ->
    Body = <<"{}">>,
    Send = fun() ->
        raw("POST", [{"x-forwarded-for", "198.51.100.1"} | json_headers(Body)], Body)
    end,
    [Send() || _ <- lists:seq(1, 5)],
    Mark = length(geo_fake_mim:log_events()),
    geo_rate ! sweep,
    _ = sys:get_state(geo_rate),
    timer:sleep(200),
    New = lists:nthtail(Mark, geo_fake_mim:log_events()),
    [#{msg := {report, #{event := rate_summary} = Summary}}] = [
        E
     || #{msg := {report, #{event := rate_summary}}} = E <- New
    ],
    2 = maps:get(session, Summary),
    0 = maps:get(renew, Summary),
    0 = maps:get(locate, Summary),
    0 = maps:get(jump, Summary),
    true = lists:all(
        fun({_K, V}) -> is_integer(V) end, [KV || {K, _} = KV <- maps:to_list(Summary), K =/= event]
    ),
    nomatch = string:find(lists:flatten(io_lib:format("~0p", [New])), "198.51.100").

json_headers(Body) ->
    [
        {"content-type", "application/json"},
        {"content-length", integer_to_list(byte_size(Body))}
    ].

%% Restart the application with trusted_proxies set, run Fun, then restore the group's setup.
with_trusted_proxies(Trusted, Config, Fun) ->
    application:stop(geo_service),
    start_app(hosts(), ?config(fake_port, Config), [
        {rate_session, {3, 60000}}, {rate_renew, {2, 60000}}, {trusted_proxies, Trusted}
    ]),
    wait_ready(15000),
    try
        Fun()
    after
        application:stop(geo_service),
        start_app(hosts(), ?config(fake_port, Config), [
            {rate_session, {3, 60000}}, {rate_renew, {2, 60000}}
        ]),
        wait_ready(15000)
    end.

%%% logger handler -----------------------------------------------------------------------

log(Event, _Config) ->
    geo_fake_mim:log_event(Event).

is_limit_event(#{msg := {report, #{event := signup_limit_reached}}}) -> true;
is_limit_event(_) -> false.

is_unauthorized_event(#{msg := {report, #{event := xmpp_admin_unauthorized}}}) -> true;
is_unauthorized_event(_) -> false.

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

start_app(Hosts, FakePort) ->
    start_app(Hosts, FakePort, []).

%% Extra overrides the defaults below: every case outside the rate group has generous limits
%% (one test identity, one IP, many requests), so only the rate group sees a limit.
start_app(Hosts, FakePort, Extra) ->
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
        %% No reconciliation sweep during this suite (ADR-022).
        {reconcile_start_delay_ms, 3600000},
        %% No delayed orphan removal outside the orphan group: it would add remove calls to the
        %% fake's log during later cases.
        {account_cleanup_delays_ms, [3600000]},
        {rate_locate, {1000000, 1}},
        {rate_session, {1000000, 1}},
        {rate_renew, {1000000, 1}},
        {trusted_proxies, ""}
    ],
    lists:foreach(
        fun({K, V}) -> application:set_env(geo_service, K, V) end,
        lists:ukeymerge(1, lists:ukeysort(1, Extra), lists:ukeysort(1, Base))
    ),
    {ok, _} = application:ensure_all_started(geo_service),
    ok.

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
delete_all_profiles() ->
    case geo_mongo:ready() of
        true ->
            {true, _} = run_command(#{
                <<"delete">> => <<"profiles">>,
                <<"deletes">> => [#{<<"q">> => #{}, <<"limit">> => 0}]
            }),
            ok;
        false ->
            ok
    end.

count_all_profiles() ->
    {true, #{<<"n">> := N}} = run_command(#{<<"count">> => <<"profiles">>}),
    N.

%% Profiles whose nickname starts with this run's prefix (any case).
count_profiles(Config) ->
    {true, #{<<"n">> := N}} = run_command(#{
        <<"count">> => <<"profiles">>,
        <<"query">> => #{
            <<"nickname">> => #{
                <<"$regex">> => list_to_binary("^" ++ ?config(prefix, Config)),
                <<"$options">> => <<"i">>
            }
        }
    }),
    N.

%% Prefix (8 characters) plus a short suffix stays within 20 characters.
nick(Config, Suffix) ->
    list_to_binary(?config(prefix, Config) ++ Suffix).

calls(Op) ->
    [C || #{op := O} = C <- geo_fake_mim:calls(), O =:= Op].

remember(Secrets) ->
    lists:foreach(fun geo_fake_mim:put_secret/1, Secrets).

remember_session(Body) ->
    #{<<"xmpp_password">> := Password, <<"token">> := Token} = json:decode(Body),
    remember([Password, Token]).

%%% Raw HTTP client ------------------------------------------------------------------------
%% Raw sockets give control over content-length vs chunked bodies and over headers.

post_json(Map) ->
    post_raw(iolist_to_binary(json:encode(Map))).

post_raw(Body) ->
    raw(
        "POST",
        [
            {"content-type", "application/json"},
            {"content-length", integer_to_list(byte_size(Body))}
        ],
        Body
    ).

raw(Method, Headers, Body) ->
    raw_to("/api/session", Method, Headers, Body).

%% Creates a session through the API and returns {Jid, Password, Token}; the secrets are
%% registered for the final log scan.
create_session(Nick) ->
    {201, _, Body} = post_json(#{<<"nickname">> => Nick}),
    #{<<"jid">> := Jid, <<"xmpp_password">> := Password, <<"token">> := Token} = json:decode(Body),
    remember([Password, Token]),
    {Jid, Password, Token}.

renew_json(Jid, Password) ->
    renew_raw(iolist_to_binary(json:encode(#{<<"jid">> => Jid, <<"xmpp_password">> => Password}))).

renew_raw(Body) ->
    raw_to(
        ?RENEW_PATH,
        "POST",
        [
            {"content-type", "application/json"},
            {"content-length", integer_to_list(byte_size(Body))}
        ],
        Body
    ).

raw_to(Path, Method, Headers, Body) ->
    Request = iolist_to_binary([
        Method,
        " ",
        Path,
        " HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\n",
        [[Name, ": ", Value, "\r\n"] || {Name, Value} <- Headers],
        "\r\n",
        Body
    ]),
    Port = ranch:get_port(geo_http),
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(Socket, Request),
    Response = recv_all(Socket, <<>>),
    gen_tcp:close(Socket),
    parse_response(Response).

chunked(Data) ->
    [integer_to_binary(byte_size(Data), 16), "\r\n", Data, "\r\n0\r\n\r\n"].

recv_all(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 20000) of
        {ok, Data} -> recv_all(Socket, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc;
        {error, econnreset} when Acc =/= <<>> -> Acc;
        {error, Reason} -> ct:fail({recv_failed, Reason})
    end.

parse_response(Response) ->
    [Head, Body] = binary:split(Response, <<"\r\n\r\n">>),
    [StatusLine | HeaderLines] = binary:split(Head, <<"\r\n">>, [global]),
    <<"HTTP/1.1 ", Code:3/binary, _/binary>> = StatusLine,
    Headers = maps:from_list([
        begin
            [Name, Value] = binary:split(Line, <<": ">>),
            {string:lowercase(Name), Value}
        end
     || Line <- HeaderLines
    ]),
    {binary_to_integer(Code), Headers, Body}.
