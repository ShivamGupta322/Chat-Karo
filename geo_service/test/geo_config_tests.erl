-module(geo_config_tests).

-include_lib("eunit/include/eunit.hrl").

parse_port_accepts_test_() ->
    [
        ?_assertEqual({ok, N}, geo_config:parse_port(In))
     || {In, N} <- [
            {8080, 8080},
            {"8080", 8080},
            {<<"8080">>, 8080},
            {0, 0},
            {65535, 65535}
        ]
    ].

parse_port_rejects_test_() ->
    [
        ?_assertEqual(error, geo_config:parse_port(In))
     || In <- [
            "", " 8080", "8080x", "-1", 65536, "65536", 8080.0, undefined, <<>>, -1, [a], [-5, 6]
        ]
    ].

parse_ip_accepts_test_() ->
    [
        ?_assertEqual({ok, Ip}, geo_config:parse_ip(In))
     || {In, Ip} <- [
            {"0.0.0.0", {0, 0, 0, 0}},
            {"127.0.0.1", {127, 0, 0, 1}},
            {<<"127.0.0.1">>, {127, 0, 0, 1}}
        ]
    ].

parse_ip_rejects_test_() ->
    [
        ?_assertEqual(error, geo_config:parse_ip(In))
     || In <- ["", "::", "localhost", "256.0.0.1", undefined, <<>>, [a], [300, 1]]
    ].

http_listen_test_() ->
    {foreach, fun save_env/0, fun restore_env/1, [
        fun(_) ->
            set(http_ip, "127.0.0.1"),
            set(http_port, "8080"),
            ?_assertEqual(
                {ok, #{ip => {127, 0, 0, 1}, port => 8080}}, geo_config:http_listen()
            )
        end,
        fun(_) ->
            unset(http_ip),
            set(http_port, "8080"),
            ?_assertEqual({error, {bad_config, http_ip}}, geo_config:http_listen())
        end,
        fun(_) ->
            set(http_ip, "127.0.0.1"),
            set(http_port, ""),
            ?_assertEqual({error, {bad_config, http_port}}, geo_config:http_listen())
        end,
        fun(_) ->
            set(http_ip, ""),
            set(http_port, ""),
            ?_assertEqual({error, {bad_config, http_ip}}, geo_config:http_listen())
        end,
        fun(_) ->
            set(http_ip, "127.0.0.1"),
            unset(http_port),
            ?_assertEqual({error, {bad_config, http_port}}, geo_config:http_listen())
        end
    ]}.

save_env() ->
    [{K, application:get_env(geo_service, K)} || K <- [http_ip, http_port]].

restore_env(Saved) ->
    lists:foreach(
        fun
            ({K, {ok, V}}) -> application:set_env(geo_service, K, V);
            ({K, undefined}) -> application:unset_env(geo_service, K)
        end,
        Saved
    ).

set(K, V) -> application:set_env(geo_service, K, V).
unset(K) -> application:unset_env(geo_service, K).

%%% MongoDB ---------------------------------------------------------------------------------

-define(PW_SENTINEL, "pw-sentinel-5k5k").
-define(MONGO_KEYS, [
    mongo_hosts,
    mongo_replica_set,
    mongo_db,
    mongo_user,
    mongo_password,
    mongo_auth_source,
    mongo_tls,
    mongo_tls_ca_file,
    mongo_pool_size
]).

hosts_of(N) ->
    string:join(["h" ++ integer_to_list(I) || I <- lists:seq(1, N)], ",").

parse_hosts_accepts_test_() ->
    [
        ?_assertEqual({ok, [{"mongo", 27017}]}, geo_config:parse_hosts("mongo:27017")),
        ?_assertEqual({ok, [{"mongo", 27017}]}, geo_config:parse_hosts("mongo")),
        ?_assertEqual(
            {ok, [{"a.example.net", 27017}, {"b.example.net", 27017}]},
            geo_config:parse_hosts("a.example.net:27017,b.example.net:27017")
        ),
        ?_assertEqual({ok, [{"127.0.0.1", 27018}]}, geo_config:parse_hosts(<<"127.0.0.1:27018">>)),
        ?_assertMatch({ok, L} when length(L) =:= 16, geo_config:parse_hosts(hosts_of(16)))
    ].

parse_hosts_rejects_test_() ->
    [
        ?_assertEqual(error, geo_config:parse_hosts(In))
     || In <- [
            "",
            " mongo",
            "mongo ",
            "mongo:",
            "mongo:0",
            "mongo:70000",
            "mongo:123456",
            "[::1]:27017",
            "a,,b",
            "mongodb://x",
            "a:b:c",
            "mon go",
            "mongo,",
            hosts_of(17),
            undefined,
            <<>>,
            [a]
        ]
    ].

replica_set_rule_test_() ->
    [
        ?_assertEqual({ok, <<>>}, geo_config:parse_replica_set("")),
        ?_assertEqual({ok, <<"atlas-abc_1.x">>}, geo_config:parse_replica_set("atlas-abc_1.x")),
        ?_assertEqual(error, geo_config:parse_replica_set("a b")),
        ?_assertEqual(error, geo_config:parse_replica_set(lists:duplicate(65, $a))),
        ?_assertEqual(error, geo_config:parse_replica_set(undefined))
    ].

db_regex_test_() ->
    Long = lists:duplicate(63, $a),
    [
        ?_assertEqual({ok, <<"chaterl_ct-1">>}, geo_config:parse_db("chaterl_ct-1")),
        ?_assertEqual({ok, list_to_binary(Long)}, geo_config:parse_db(Long)),
        ?_assertEqual(error, geo_config:parse_db("")),
        ?_assertEqual(error, geo_config:parse_db("a.b")),
        ?_assertEqual(error, geo_config:parse_db("a/b")),
        ?_assertEqual(error, geo_config:parse_db(Long ++ "a")),
        ?_assertEqual(error, geo_config:parse_db(undefined))
    ].

user_and_password_charset_test_() ->
    [
        ?_assertEqual({ok, <<"ct.user@x-1_">>}, geo_config:parse_user("ct.user@x-1_")),
        ?_assertEqual({ok, <<>>}, geo_config:parse_user("")),
        ?_assertEqual(error, geo_config:parse_user("a b")),
        ?_assertEqual(error, geo_config:parse_user(lists:duplicate(129, $a))),
        ?_assertEqual({ok, <<"pa$$w0rd!">>}, geo_config:parse_password("pa$$w0rd!")),
        ?_assertEqual({ok, <<>>}, geo_config:parse_password("")),
        ?_assertEqual(error, geo_config:parse_password([$a, $", $b])),
        ?_assertEqual(error, geo_config:parse_password([$a, $\\, $b])),
        ?_assertEqual(error, geo_config:parse_password([$a, 10, $b])),
        ?_assertEqual(error, geo_config:parse_password([$a, 0])),
        ?_assertEqual(error, geo_config:parse_password([$a, 127])),
        ?_assertEqual(error, geo_config:parse_password([$a, 200])),
        ?_assertEqual(error, geo_config:parse_password([$a, 955])),
        ?_assertEqual({ok, <<"~ ">>}, geo_config:parse_password("~ ")),
        ?_assertEqual(error, geo_config:parse_password(undefined))
    ].

auth_source_test_() ->
    [
        ?_assertEqual({ok, <<"admin">>}, geo_config:parse_auth_source("")),
        ?_assertEqual({ok, <<"mydb">>}, geo_config:parse_auth_source("mydb")),
        ?_assertEqual(error, geo_config:parse_auth_source("a.b")),
        ?_assertEqual(error, geo_config:parse_auth_source(undefined))
    ].

tls_strictness_test_() ->
    [
        ?_assertEqual({ok, true}, geo_config:parse_tls("true")),
        ?_assertEqual({ok, false}, geo_config:parse_tls("false")),
        ?_assertEqual({ok, false}, geo_config:parse_tls("")),
        ?_assertEqual(error, geo_config:parse_tls("TRUE")),
        ?_assertEqual(error, geo_config:parse_tls("1")),
        ?_assertEqual(error, geo_config:parse_tls("yes")),
        ?_assertEqual(error, geo_config:parse_tls(true)),
        ?_assertEqual(error, geo_config:parse_tls(undefined))
    ].

%% The "" case loads the OS trust store, which is slow on some machines (over 4 s on Windows).
%% The timeout must wrap that single test: a group timeout does not lift eunit's 5 s per-test default.
tls_ca_file_test_() ->
    [
        ?_assertEqual(error, geo_config:parse_tls_ca_file("/definitely/not/here.pem")),
        ?_assertEqual(error, geo_config:parse_tls_ca_file(undefined)),
        {timeout, 120, ?_assertEqual({ok, os}, geo_config:parse_tls_ca_file(""))},
        ?_assertMatch({ok, _}, geo_config:parse_tls_ca_file(code:which(?MODULE)))
    ].

pool_size_bounds_test_() ->
    [
        ?_assertEqual({ok, 5}, geo_config:parse_pool_size("")),
        ?_assertEqual({ok, 1}, geo_config:parse_pool_size("1")),
        ?_assertEqual({ok, 50}, geo_config:parse_pool_size("50")),
        ?_assertEqual({ok, 7}, geo_config:parse_pool_size(<<"7">>)),
        ?_assertEqual(error, geo_config:parse_pool_size("0")),
        ?_assertEqual(error, geo_config:parse_pool_size("51")),
        ?_assertEqual(error, geo_config:parse_pool_size("-1")),
        ?_assertEqual(error, geo_config:parse_pool_size("5x")),
        ?_assertEqual(error, geo_config:parse_pool_size("100")),
        ?_assertEqual(error, geo_config:parse_pool_size(5))
    ].

mongo_test_() ->
    {foreach, fun save_mongo_env/0, fun restore_env/1, [
        fun(_) ->
            base_mongo(#{}),
            ?_assertEqual(
                {ok, #{
                    seed => {single, "mongo:27017"},
                    database => <<"chaterl">>,
                    auth => none,
                    tls => false,
                    pool_size => 5
                }},
                geo_config:mongo()
            )
        end,
        fun(_) ->
            base_mongo(#{
                mongo_hosts => "a.example.net:27017,b.example.net",
                mongo_replica_set => "atlas-rs",
                mongo_user => "svc",
                mongo_password => "pw1",
                mongo_pool_size => "9"
            }),
            ?_assertEqual(
                {ok, #{
                    seed => {rs, <<"atlas-rs">>, ["a.example.net:27017", "b.example.net:27017"]},
                    database => <<"chaterl">>,
                    auth => #{user => <<"svc">>, password => <<"pw1">>, source => <<"admin">>},
                    tls => false,
                    pool_size => 9
                }},
                geo_config:mongo()
            )
        end,
        fun(_) ->
            base_mongo(#{mongo_replica_set => "rs0"}),
            ?_assertMatch({ok, #{seed := {rs, <<"rs0">>, ["mongo:27017"]}}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_hosts => "a:1,b:2"}),
            ?_assertEqual({error, {bad_config, mongo_replica_set}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_hosts => ""}),
            ?_assertEqual({error, {bad_config, mongo_hosts}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{}),
            unset(mongo_hosts),
            ?_assertEqual({error, {bad_config, mongo_hosts}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_db => ""}),
            ?_assertEqual({error, {bad_config, mongo_db}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_user => "svc"}),
            ?_assertEqual({error, {bad_config, mongo_password}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_password => "pw"}),
            ?_assertEqual({error, {bad_config, mongo_user}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_user => "svc", mongo_password => [$a, $", $b]}),
            ?_assertEqual({error, {bad_config, mongo_password}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_user => "svc", mongo_password => [$a, 200, $b]}),
            ?_assertEqual({error, {bad_config, mongo_password}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_user => "svc", mongo_password => "pw", mongo_auth_source => "mydb"}),
            ?_assertMatch({ok, #{auth := #{source := <<"mydb">>}}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_tls => "TRUE"}),
            ?_assertEqual({error, {bad_config, mongo_tls}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_tls => "true", mongo_tls_ca_file => "/definitely/not/here.pem"}),
            ?_assertEqual({error, {bad_config, mongo_tls_ca_file}}, geo_config:mongo())
        end,
        fun(_) ->
            %% The CA file is ignored (even if bogus) while TLS is off.
            base_mongo(#{mongo_tls => "false", mongo_tls_ca_file => "/definitely/not/here.pem"}),
            ?_assertMatch({ok, #{tls := false}}, geo_config:mongo())
        end,
        fun(_) ->
            File = code:which(?MODULE),
            base_mongo(#{mongo_tls => "true", mongo_tls_ca_file => File}),
            ?_assertMatch({ok, #{tls := #{ca := File}}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_pool_size => "51"}),
            ?_assertEqual({error, {bad_config, mongo_pool_size}}, geo_config:mongo())
        end,
        %% Validation order: hosts, replica_set, db, user, password, auth_source, tls,
        %% tls_ca_file, pool_size.
        fun(_) ->
            base_mongo(#{mongo_hosts => "", mongo_db => "", mongo_pool_size => "99"}),
            ?_assertEqual({error, {bad_config, mongo_hosts}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{
                mongo_db => "", mongo_user => "svc", mongo_tls => "x", mongo_pool_size => "99"
            }),
            ?_assertEqual({error, {bad_config, mongo_db}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_user => "svc", mongo_tls => "x", mongo_pool_size => "99"}),
            ?_assertEqual({error, {bad_config, mongo_password}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{mongo_tls => "x", mongo_pool_size => "99"}),
            ?_assertEqual({error, {bad_config, mongo_tls}}, geo_config:mongo())
        end,
        fun(_) ->
            base_mongo(#{
                mongo_tls => "true", mongo_tls_ca_file => "/nope.pem", mongo_pool_size => "99"
            }),
            ?_assertEqual({error, {bad_config, mongo_tls_ca_file}}, geo_config:mongo())
        end,
        %% No returned term contains the password (invalid or valid password, failing later key).
        fun(_) ->
            base_mongo(#{
                mongo_user => "svc",
                mongo_password => ?PW_SENTINEL ++ [$"],
                mongo_pool_size => "x"
            }),
            ?_assertEqual(nomatch, string:find(printed(geo_config:mongo()), ?PW_SENTINEL))
        end,
        fun(_) ->
            base_mongo(#{
                mongo_user => "svc", mongo_password => ?PW_SENTINEL ++ "-ok", mongo_pool_size => "x"
            }),
            Result = geo_config:mongo(),
            [
                ?_assertEqual({error, {bad_config, mongo_pool_size}}, Result),
                ?_assertEqual(nomatch, string:find(printed(Result), ?PW_SENTINEL))
            ]
        end
    ]}.

printed(Term) -> lists:flatten(io_lib:format("~0p", [Term])).

save_mongo_env() ->
    [{K, application:get_env(geo_service, K)} || K <- ?MONGO_KEYS].

%% A valid standalone config, with overrides.
base_mongo(Overrides) ->
    Base = #{
        mongo_hosts => "mongo:27017",
        mongo_replica_set => "",
        mongo_db => "chaterl",
        mongo_user => "",
        mongo_password => "",
        mongo_auth_source => "",
        mongo_tls => "",
        mongo_tls_ca_file => "",
        mongo_pool_size => ""
    },
    maps:foreach(fun set/2, maps:merge(Base, Overrides)).

%%% session() -------------------------------------------------------------------------------

-define(SESSION_KEYS, [
    jwt_secret,
    room_name_secret,
    xmpp_domain,
    mim_admin_url,
    mim_admin_user,
    mim_admin_password,
    xmpp_room_owner
]).
-define(GOOD_ROOM_SECRET, "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210").
-define(GOOD_SECRET, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef").

jwt_secret_accepts_test_() ->
    [
        ?_assertEqual({ok, <<?GOOD_SECRET>>}, geo_config:parse_jwt_secret(?GOOD_SECRET)),
        ?_assertEqual({ok, <<?GOOD_SECRET>>}, geo_config:parse_jwt_secret(<<?GOOD_SECRET>>)),
        ?_assertMatch({ok, _}, geo_config:parse_jwt_secret(lists:duplicate(32, $a) ++ "bcdefghij")),
        ?_assertMatch({ok, _}, geo_config:parse_jwt_secret(sample_secret(512)))
    ].

jwt_secret_rejects_test_() ->
    [
        ?_assertEqual(error, geo_config:parse_jwt_secret(In))
     || In <- [
            "",
            undefined,
            sample_secret(31),
            lists:duplicate(32, $a),
            "change-me-to-a-long-random-string",
            string:uppercase("change-me-") ++ sample_secret(54),
            "Change-Me-" ++ sample_secret(54),
            sample_secret(40) ++ "\"",
            sample_secret(40) ++ "\\",
            sample_secret(40) ++ "\r",
            sample_secret(40) ++ [200],
            sample_secret(513)
        ]
    ].

xmpp_domain_test_() ->
    [
        ?_assertEqual(
            {ok, <<"chaterl.localhost">>}, geo_config:parse_xmpp_domain("chaterl.localhost")
        ),
        ?_assertEqual(error, geo_config:parse_xmpp_domain("")),
        ?_assertEqual(error, geo_config:parse_xmpp_domain("a b")),
        ?_assertEqual(error, geo_config:parse_xmpp_domain("a/b")),
        ?_assertEqual(error, geo_config:parse_xmpp_domain(lists:duplicate(254, $a))),
        %% MongooseIM lowercases JIDs, so an uppercase domain is rejected.
        ?_assertEqual(error, geo_config:parse_xmpp_domain("Chaterl.Localhost")),
        ?_assertEqual(error, geo_config:parse_xmpp_domain("CHATERL.LOCALHOST"))
    ].

admin_url_test_() ->
    [
        ?_assertEqual(
            {ok, "http://mongooseim:5551/api/graphql"},
            geo_config:parse_admin_url("http://mongooseim:5551/api/graphql")
        )
        | [
            ?_assertEqual(error, geo_config:parse_admin_url(In))
         || In <- [
                "",
                "https://mongooseim:5551/api/graphql",
                "ftp://h/x",
                "http://u:p@h/x",
                "http:///x",
                "http://h",
                "http://h/x?q=1",
                "http://h/x#f",
                "http://h/a b",
                undefined
            ]
        ]
    ].

admin_user_and_password_test_() ->
    [
        ?_assertEqual({ok, <<"admin">>}, geo_config:parse_admin_user("admin")),
        ?_assertEqual(error, geo_config:parse_admin_user("")),
        ?_assertEqual(error, geo_config:parse_admin_user("a:b")),
        ?_assertEqual(error, geo_config:parse_admin_user("a b")),
        ?_assertEqual({ok, <<"pw 1">>}, geo_config:parse_admin_password("pw 1")),
        ?_assertEqual(error, geo_config:parse_admin_password("")),
        ?_assertEqual(error, geo_config:parse_admin_password("a\"b")),
        ?_assertEqual(error, geo_config:parse_admin_password("a\b")),
        ?_assertEqual(error, geo_config:parse_admin_password("a\r"))
    ].

room_owner_accepts_test_() ->
    [
        ?_assertEqual({ok, <<"nearby-rooms">>}, geo_config:parse_room_owner("nearby-rooms")),
        ?_assertEqual({ok, <<"nearby-rooms">>}, geo_config:parse_room_owner(<<"nearby-rooms">>)),
        ?_assertEqual({ok, <<"abc">>}, geo_config:parse_room_owner("abc")),
        ?_assertMatch({ok, _}, geo_config:parse_room_owner(lists:duplicate(32, $a))),
        %% u + 31 hex is too short for the pseudonymous shape; u + 31 non-hex is not hex
        ?_assertMatch({ok, _}, geo_config:parse_room_owner("u" ++ lists:duplicate(31, $a))),
        ?_assertMatch({ok, _}, geo_config:parse_room_owner("u" ++ lists:duplicate(31, $g)))
    ].

room_owner_rejects_test_() ->
    [
        ?_assertEqual(error, geo_config:parse_room_owner(In))
     || In <- [
            "",
            "Nearby",
            "n",
            "ne",
            lists:duplicate(33, $a),
            "u0123456789abcdef0123456789abcdef",
            "a b",
            "1abc",
            "-abc",
            "ab_c",
            "ab@c",
            undefined,
            123,
            [a, b]
        ]
    ].

room_name_secret_accepts_test_() ->
    [
        ?_assertEqual(
            {ok, <<?GOOD_ROOM_SECRET>>}, geo_config:parse_room_name_secret(?GOOD_ROOM_SECRET)
        ),
        ?_assertEqual(
            {ok, <<?GOOD_ROOM_SECRET>>}, geo_config:parse_room_name_secret(<<?GOOD_ROOM_SECRET>>)
        ),
        ?_assertMatch({ok, _}, geo_config:parse_room_name_secret(sample_secret(512)))
    ].

room_name_secret_rejects_test_() ->
    [
        ?_assertEqual(error, geo_config:parse_room_name_secret(In))
     || In <- [
            "",
            undefined,
            sample_secret(31),
            sample_secret(513),
            lists:duplicate(32, $a),
            "change-me-to-another-long-random-string",
            "Change-Me-" ++ sample_secret(54),
            sample_secret(40) ++ "\"",
            sample_secret(40) ++ "\\",
            123,
            [a, b]
        ]
    ].

session_test_() ->
    {foreach, fun save_session_env/0, fun restore_env/1, [
        fun(_) ->
            base_session(#{}),
            [
                ?_assertMatch(
                    {ok, #{
                        jwt_secret := <<?GOOD_SECRET>>,
                        room_name_key := <<?GOOD_ROOM_SECRET>>,
                        xmpp_domain := <<"chaterl.localhost">>,
                        muc_domain := <<"muc.chaterl.localhost">>,
                        room_owner := <<"nearby-rooms">>,
                        admin := #{
                            url := "http://mongooseim:5551/api/graphql",
                            authorization := <<"Basic ", _/binary>>,
                            password := <<"adm1n pw">>
                        }
                    }},
                    geo_config:session()
                ),
                ?_assertMatch(
                    {ok, #{admin := #{basic_b64 := B}}} when
                        B =:= <<"YWRtaW46YWRtMW4gcHc=">>,
                    geo_config:session()
                )
            ]
        end
        | [
            fun(_) ->
                base_session(#{Key => Value}),
                ?_assertEqual({error, {bad_config, Key}}, geo_config:session())
            end
         || {Key, Value} <- [
                {jwt_secret, ""},
                {jwt_secret, "short"},
                {jwt_secret, lists:duplicate(40, $a)},
                {room_name_secret, ""},
                {room_name_secret, "short"},
                {room_name_secret, lists:duplicate(40, $a)},
                {room_name_secret, "change-me-to-another-long-random-string"},
                %% must differ from the JWT secret (ADR-023)
                {room_name_secret, ?GOOD_SECRET},
                {xmpp_domain, ""},
                {mim_admin_url, "https://mongooseim:5551/api/graphql"},
                {mim_admin_user, ""},
                {mim_admin_password, ""},
                {xmpp_room_owner, ""},
                {xmpp_room_owner, "Nearby"}
            ]
        ] ++
            [
                %% The first invalid key in order wins.
                fun(_) ->
                    base_session(#{jwt_secret => "", mim_admin_url => "x"}),
                    ?_assertEqual({error, {bad_config, jwt_secret}}, geo_config:session())
                end,
                fun(_) ->
                    base_session(#{}),
                    unset(xmpp_domain),
                    ?_assertEqual({error, {bad_config, xmpp_domain}}, geo_config:session())
                end,
                fun(_) ->
                    base_session(#{}),
                    unset(room_name_secret),
                    ?_assertEqual({error, {bad_config, room_name_secret}}, geo_config:session())
                end,
                %% The room-name secret is validated after the room owner.
                fun(_) ->
                    base_session(#{xmpp_room_owner => "Bad Owner", room_name_secret => ""}),
                    ?_assertEqual({error, {bad_config, xmpp_room_owner}}, geo_config:session())
                end,
                %% Neither the value nor an equal-to-JWT value is echoed in the error.
                fun(_) ->
                    base_session(#{room_name_secret => ?PW_SENTINEL ++ "\""}),
                    Result = geo_config:session(),
                    [
                        ?_assertEqual({error, {bad_config, room_name_secret}}, Result),
                        ?_assertEqual(nomatch, string:find(printed(Result), ?PW_SENTINEL))
                    ]
                end,
                fun(_) ->
                    base_session(#{}),
                    unset(xmpp_room_owner),
                    ?_assertEqual({error, {bad_config, xmpp_room_owner}}, geo_config:session())
                end,
                %% The room owner is validated last.
                fun(_) ->
                    base_session(#{xmpp_room_owner => "Bad Owner", mim_admin_user => ""}),
                    ?_assertEqual({error, {bad_config, mim_admin_user}}, geo_config:session())
                end,
                fun(_) ->
                    base_session(#{xmpp_room_owner => ?PW_SENTINEL ++ "!"}),
                    Result = geo_config:session(),
                    [
                        ?_assertEqual({error, {bad_config, xmpp_room_owner}}, Result),
                        ?_assertEqual(nomatch, string:find(printed(Result), ?PW_SENTINEL))
                    ]
                end,
                %% No error ever contains the offending value.
                fun(_) ->
                    base_session(#{jwt_secret => ?PW_SENTINEL ++ "\""}),
                    Result = geo_config:session(),
                    [
                        ?_assertEqual({error, {bad_config, jwt_secret}}, Result),
                        ?_assertEqual(nomatch, string:find(printed(Result), ?PW_SENTINEL))
                    ]
                end,
                fun(_) ->
                    base_session(#{mim_admin_password => ?PW_SENTINEL ++ "\"", mim_admin_user => ""}),
                    Result = geo_config:session(),
                    [
                        ?_assertEqual({error, {bad_config, mim_admin_user}}, Result),
                        ?_assertEqual(nomatch, string:find(printed(Result), ?PW_SENTINEL))
                    ]
                end
            ]
    ]}.

muc_domain_test_() ->
    Domain = fun(N) -> lists:duplicate(N, $a) end,
    [
        ?_assertEqual(<<"muc.chaterl.localhost">>, geo_config:muc_domain(<<"chaterl.localhost">>)),
        {foreach, fun save_session_env/0, fun restore_env/1, [
            fun(_) ->
                base_session(#{xmpp_domain => Domain(249)}),
                ?_assertMatch({ok, #{muc_domain := <<"muc.", _:249/binary>>}}, geo_config:session())
            end,
            fun(_) ->
                base_session(#{xmpp_domain => Domain(250)}),
                Result = geo_config:session(),
                [
                    ?_assertEqual({error, {bad_config, xmpp_domain}}, Result),
                    ?_assertEqual(nomatch, string:find(printed(Result), Domain(20)))
                ]
            end
        ]}
    ].

save_session_env() ->
    [{K, application:get_env(geo_service, K)} || K <- ?SESSION_KEYS].

%% A valid session config, with overrides.
base_session(Overrides) ->
    Base = #{
        jwt_secret => ?GOOD_SECRET,
        room_name_secret => ?GOOD_ROOM_SECRET,
        xmpp_domain => "chaterl.localhost",
        mim_admin_url => "http://mongooseim:5551/api/graphql",
        mim_admin_user => "admin",
        mim_admin_password => "adm1n pw",
        xmpp_room_owner => "nearby-rooms"
    },
    maps:foreach(fun set/2, maps:merge(Base, Overrides)).

%% N printable characters with plenty of distinct ones.
sample_secret(N) ->
    Alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
    [lists:nth(1 + (I rem length(Alphabet)), Alphabet) || I <- lists:seq(0, N - 1)].

%%% reconcile() -----------------------------------------------------------------------------

-define(RECONCILE_DEFAULTS, #{
    start_delay_ms => 5000,
    sweep_interval_ms => 900000,
    expiry_ms => 1800000,
    expiry_tick_ms => 60000,
    max_rows => 100000
}).
%% {map key, application env key, min, max}
-define(RECONCILE_KEYS, [
    {start_delay_ms, reconcile_start_delay_ms, 0, 3600000},
    {sweep_interval_ms, reconcile_sweep_interval_ms, 100, 86400000},
    {expiry_ms, membership_expiry_ms, 1000, 604800000},
    {expiry_tick_ms, membership_expiry_tick_ms, 100, 3600000},
    {max_rows, membership_max_rows, 100, 10000000}
]).

reconcile_test_() ->
    {foreach, fun save_reconcile_env/0, fun restore_env/1, [
        fun(_) ->
            [unset(Env) || {_, Env, _, _} <- ?RECONCILE_KEYS],
            ?_assertEqual({ok, ?RECONCILE_DEFAULTS}, geo_config:reconcile())
        end,
        %% the application defaults (geo_service.app.src) agree with the module's
        fun(_) ->
            _ = application:load(geo_service),
            {ok, Env} = application:get_key(geo_service, env),
            ?_assertEqual(
                [
                    {EnvKey, maps:get(Key, ?RECONCILE_DEFAULTS)}
                 || {Key, EnvKey, _, _} <- ?RECONCILE_KEYS
                ],
                [{EnvKey, proplists:get_value(EnvKey, Env)} || {_, EnvKey, _, _} <- ?RECONCILE_KEYS]
            )
        end
        | [
            fun(_) ->
                set(Env, Value),
                ?_assertEqual(
                    {ok, maps:put(Key, Value, ?RECONCILE_DEFAULTS)}, geo_config:reconcile()
                )
            end
         || {Key, Env, Min, Max} <- ?RECONCILE_KEYS, Value <- [Min, Max]
        ] ++
            [
                fun(_) ->
                    set(Env, Value),
                    Result = geo_config:reconcile(),
                    [
                        ?_assertEqual({error, {bad_config, Env}}, Result),
                        ?_assertEqual(nomatch, string:find(printed(Result), "sentinel"))
                    ]
                end
             || {_Key, Env, Min, Max} <- ?RECONCILE_KEYS,
                Value <- [
                    Min - 1,
                    Max + 1,
                    "5000",
                    <<"5000">>,
                    5.0,
                    sentinel,
                    "sentinel",
                    undefined
                ]
            ] ++
            [
                %% the first bad key in validation order is the one reported
                fun(_) ->
                    set(membership_expiry_ms, 1),
                    set(membership_max_rows, 1),
                    ?_assertEqual(
                        {error, {bad_config, membership_expiry_ms}}, geo_config:reconcile()
                    )
                end
            ]
    ]}.

save_reconcile_env() ->
    [{K, application:get_env(geo_service, K)} || {_, K, _, _} <- ?RECONCILE_KEYS].

%%% rate() ----------------------------------------------------------------------------------

-define(RATE_KEYS, [
    trusted_proxies,
    rate_locate,
    rate_places,
    rate_report,
    rate_session,
    rate_renew,
    jump_max_speed_mps,
    jump_reset_after_ms,
    rate_sweep_interval_ms,
    rate_max_rows
]).

rate_defaults_test_() ->
    {setup, fun save_rate_env/0, fun restore_env/1, fun(_) ->
        [unset(K) || K <- ?RATE_KEYS],
        [
            ?_assertEqual(
                {ok, #{
                    buckets => #{
                        locate => #{capacity => 10, interval_ms => 5000},
                        places => #{capacity => 20, interval_ms => 3000},
                        report => #{capacity => 5, interval_ms => 60000},
                        session => #{capacity => 10, interval_ms => 60000},
                        renew => #{capacity => 20, interval_ms => 6000}
                    },
                    max_speed_mps => 100,
                    reset_after_ms => 3600000,
                    sweep_interval_ms => 60000,
                    max_rows => 100000,
                    trusted_proxies => []
                }},
                geo_config:rate()
            )
        ]
    end}.

%% The .app.src defaults are the same values (the module repeats them for use without the app).
rate_defaults_match_the_app_file_test() ->
    {ok, [{application, geo_service, Props}]} = file:consult(app_src()),
    Env = proplists:get_value(env, Props),
    {ok, Rate} = with_env([{K, proplists:get_value(K, Env)} || K <- ?RATE_KEYS -- [trusted_proxies]]),
    ?assertMatch(
        #{
            buckets := #{
                locate := #{capacity := 10, interval_ms := 5000},
                places := #{capacity := 20, interval_ms := 3000},
                report := #{capacity := 5, interval_ms := 60000},
                session := #{capacity := 10, interval_ms := 60000},
                renew := #{capacity := 20, interval_ms := 6000}
            },
            max_speed_mps := 100,
            reset_after_ms := 3600000,
            sweep_interval_ms := 60000,
            max_rows := 100000,
            trusted_proxies := []
        },
        Rate
    ).

app_src() ->
    Beam = code:which(geo_config),
    filename:join([filename:dirname(Beam), "..", "src", "geo_service.app.src"]).

with_env(Pairs) ->
    Saved = save_rate_env(),
    try
        [unset(K) || K <- ?RATE_KEYS],
        [set(K, V) || {K, V} <- Pairs],
        geo_config:rate()
    after
        restore_env(Saved)
    end.

rate_valid_values_test_() ->
    Cases = [
        {rate_locate, {1, 1}, fun(#{buckets := #{locate := B}}) -> B end, #{
            capacity => 1, interval_ms => 1
        }},
        {rate_locate, {1000000, 86400000}, fun(#{buckets := #{locate := B}}) -> B end, #{
            capacity => 1000000, interval_ms => 86400000
        }},
        {rate_places, {4, 1000}, fun(#{buckets := #{places := B}}) -> B end, #{
            capacity => 4, interval_ms => 1000
        }},
        {rate_session, {3, 60000}, fun(#{buckets := #{session := B}}) -> B end, #{
            capacity => 3, interval_ms => 60000
        }},
        {rate_renew, {7, 1500}, fun(#{buckets := #{renew := B}}) -> B end, #{
            capacity => 7, interval_ms => 1500
        }},
        {jump_max_speed_mps, 1, fun(#{max_speed_mps := V}) -> V end, 1},
        {jump_max_speed_mps, 100000, fun(#{max_speed_mps := V}) -> V end, 100000},
        {jump_reset_after_ms, 60000, fun(#{reset_after_ms := V}) -> V end, 60000},
        {jump_reset_after_ms, 86400000, fun(#{reset_after_ms := V}) -> V end, 86400000},
        {rate_sweep_interval_ms, 1000, fun(#{sweep_interval_ms := V}) -> V end, 1000},
        {rate_sweep_interval_ms, 3600000, fun(#{sweep_interval_ms := V}) -> V end, 3600000},
        {rate_max_rows, 1000, fun(#{max_rows := V}) -> V end, 1000},
        {rate_max_rows, 10000000, fun(#{max_rows := V}) -> V end, 10000000}
    ],
    [
        ?_assertEqual({ok, Expected}, begin
            {ok, Cfg} = with_env([{Key, Value}]),
            {ok, Pick(Cfg)}
        end)
     || {Key, Value, Pick, Expected} <- Cases
    ].

rate_invalid_values_test_() ->
    Bad = [
        {rate_locate, [
            {0, 5000},
            {1000001, 5000},
            {10, 0},
            {10, 86400001},
            {10},
            10,
            "10",
            <<"x">>,
            {1.0, 1},
            {a, b},
            undefined
        ]},
        {rate_places, [{0, 1}, 5, {1}]},
        {rate_report, [{0, 1}, 5, {1}]},
        {rate_session, [{0, 1}, {1, 0}, 5, {}]},
        {rate_renew, [{-1, 1}, {1, -1}, [], {1, 2, 3}]},
        {jump_max_speed_mps, [0, -1, 100001, 1.5, "100", undefined, <<"100">>]},
        {jump_reset_after_ms, [0, 59999, 86400001, 3600000.0, "3600000", undefined]},
        {rate_sweep_interval_ms, [0, 999, 3600001, 1.5e3, "60000", undefined]},
        {rate_max_rows, [0, 999, 10000001, 1.0e5, "100000", undefined]},
        {trusted_proxies, ["junk", "0.0.0.0/0", "::/0", "10.0.0.0/33", 42, {a}, "1.2.3.4,", [300]]}
    ],
    [
        begin
            Result = with_env([{Key, Value}]),
            [
                ?_assertEqual({error, {bad_config, Key}}, Result),
                %% the key only, never the value
                ?_assertEqual(nomatch, string:find(printed(Result), "junk"))
            ]
        end
     || {Key, Values} <- Bad, Value <- Values
    ].

rate_first_bad_key_wins_test() ->
    ?assertEqual(
        {error, {bad_config, trusted_proxies}},
        with_env([{trusted_proxies, "junk"}, {rate_locate, {0, 0}}, {rate_max_rows, 1}])
    ),
    ?assertEqual(
        {error, {bad_config, rate_locate}},
        with_env([{rate_locate, {0, 0}}, {rate_max_rows, 1}])
    ).

rate_trusted_proxies_test_() ->
    [
        ?_assertMatch({ok, #{trusted_proxies := []}}, with_env([])),
        ?_assertMatch({ok, #{trusted_proxies := []}}, with_env([{trusted_proxies, ""}])),
        ?_assertMatch({ok, #{trusted_proxies := []}}, with_env([{trusted_proxies, <<>>}])),
        ?_assertMatch({ok, #{trusted_proxies := []}}, with_env([{trusted_proxies, undefined}])),
        ?_assertMatch(
            {ok, #{trusted_proxies := [{{172, 20, 0, 0}, 16}, {{203, 0, 113, 5}, 32}]}},
            with_env([{trusted_proxies, "172.20.9.9/16, 203.0.113.5"}])
        )
    ].

save_rate_env() ->
    [{K, application:get_env(geo_service, K)} || K <- ?RATE_KEYS].

%%% account_cleanup() (slice 4c-2) ----------------------------------------------------------

account_cleanup_test_() ->
    Bad = {error, {bad_config, account_cleanup_delays_ms}},
    {foreach,
        fun() ->
            [
                {account_cleanup_delays_ms,
                    application:get_env(geo_service, account_cleanup_delays_ms)}
            ]
        end,
        fun restore_env/1,
        [
            fun(_) ->
                unset(account_cleanup_delays_ms),
                ?_assertEqual({ok, [30000, 90000]}, geo_config:account_cleanup())
            end,
            fun(_) ->
                set(account_cleanup_delays_ms, [100, 3600000]),
                ?_assertEqual({ok, [100, 3600000]}, geo_config:account_cleanup())
            end,
            fun(_) ->
                set(account_cleanup_delays_ms, [1, 2, 3, 4, 5]),
                ?_assertEqual(Bad, geo_config:account_cleanup())
            end,
            fun(_) ->
                set(account_cleanup_delays_ms, [200, 200, 200, 200, 200]),
                ?_assertEqual({ok, [200, 200, 200, 200, 200]}, geo_config:account_cleanup())
            end
        ] ++
            [
                fun(_) ->
                    set(account_cleanup_delays_ms, V),
                    ?_assertEqual(Bad, geo_config:account_cleanup())
                end
             || V <- [
                    [],
                    [99],
                    [3600001],
                    [200, 200, 200, 200, 200, 200],
                    30000,
                    "30000",
                    [1.5],
                    undefined
                ]
            ]}.

account_cleanup_default_matches_the_app_file_test() ->
    {ok, [{application, geo_service, Props}]} = file:consult(app_src()),
    Env = proplists:get_value(env, Props),
    ?assertEqual([30000, 90000], proplists:get_value(account_cleanup_delays_ms, Env)).

%%% room_janitor() (slice 4d-1) -------------------------------------------------------------

room_janitor_test_() ->
    Keys = [room_idle_ms, room_janitor_interval_ms],
    {foreach, fun() -> [{K, application:get_env(geo_service, K)} || K <- Keys] end,
        fun restore_env/1,
        [
            fun(_) ->
                unset(room_idle_ms),
                unset(room_janitor_interval_ms),
                ?_assertEqual(
                    {ok, #{idle_ms => 86400000, interval_ms => 600000}}, geo_config:room_janitor()
                )
            end,
            fun(_) ->
                set(room_idle_ms, 60000),
                set(room_janitor_interval_ms, 1000),
                ?_assertEqual(
                    {ok, #{idle_ms => 60000, interval_ms => 1000}}, geo_config:room_janitor()
                )
            end,
            fun(_) ->
                set(room_idle_ms, 518400000),
                set(room_janitor_interval_ms, 86400000),
                ?_assertEqual(
                    {ok, #{idle_ms => 518400000, interval_ms => 86400000}},
                    geo_config:room_janitor()
                )
            end
        ] ++
            [
                fun(_) ->
                    unset(room_janitor_interval_ms),
                    set(room_idle_ms, V),
                    ?_assertEqual({error, {bad_config, room_idle_ms}}, geo_config:room_janitor())
                end
             || V <- [59999, 518400001, 0, -1, 1.5, "86400000", undefined]
            ] ++
            [
                fun(_) ->
                    unset(room_idle_ms),
                    set(room_janitor_interval_ms, V),
                    ?_assertEqual(
                        {error, {bad_config, room_janitor_interval_ms}}, geo_config:room_janitor()
                    )
                end
             || V <- [999, 86400001, 0, 2.0, "600000"]
            ]}.

%% The idle window must stay shorter than the rooms TTL index (7 days), which is the backstop.
room_janitor_default_matches_the_app_file_test() ->
    {ok, [{application, geo_service, Props}]} = file:consult(app_src()),
    Env = proplists:get_value(env, Props),
    ?assertEqual(86400000, proplists:get_value(room_idle_ms, Env)),
    ?assertEqual(600000, proplists:get_value(room_janitor_interval_ms, Env)),
    ?assert(proplists:get_value(room_idle_ms, Env) < 7 * 24 * 3600 * 1000).
