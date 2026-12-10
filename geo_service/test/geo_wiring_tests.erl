%% The room-name key (ADR-023) is a secret: redacted from logs, and handed to the locate handler
%% only.
-module(geo_wiring_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ROOM_KEY, <<"room-key-0123456789-abcdefghijklmnop">>).
-define(JWT, <<"jwt-key-0123456789-abcdefghijklmnopqrs">>).

session_cfg() ->
    #{
        jwt_secret => ?JWT,
        room_name_key => ?ROOM_KEY,
        xmpp_domain => <<"chaterl.localhost">>,
        muc_domain => <<"muc.chaterl.localhost">>,
        room_owner => <<"nearby-rooms">>,
        admin => #{
            url => "http://127.0.0.1:1/api/graphql",
            authorization => <<"Basic x">>,
            basic_b64 => <<"x">>,
            password => <<"adm1n-pw">>
        }
    }.

room_name_key_is_a_redaction_secret_test() ->
    Mongo = #{auth => none},
    Secrets = geo_service_app:secrets(Mongo, session_cfg()),
    ?assert(lists:member(?ROOM_KEY, Secrets)),
    ?assert(lists:member(?JWT, Secrets)),
    #{msg := Out} = geo_log_redact:filter(
        #{level => error, msg => {report, #{k => ?ROOM_KEY}}, meta => #{}},
        geo_log_redact:args(Secrets)
    ),
    ?assertEqual({report, #{k => <<"[REDACTED]">>}}, Out).

room_name_key_only_reaches_the_locate_handler_test() ->
    Dispatch = geo_http:dispatch(session_cfg()),
    Handlers = [{H, Opts} || {H, Opts} <- handlers(Dispatch)],
    {geo_http_locate, LocateCfg} = lists:keyfind(geo_http_locate, 1, Handlers),
    ?assertEqual(?ROOM_KEY, maps:get(room_name_key, LocateCfg)),
    {geo_http_session, SessionCfg} = lists:keyfind(geo_http_session, 1, Handlers),
    {geo_http_session_renew, RenewCfg} = lists:keyfind(geo_http_session_renew, 1, Handlers),
    ?assertNot(maps:is_key(room_name_key, SessionCfg)),
    ?assertNot(maps:is_key(room_name_key, RenewCfg)),
    %% no handler's opts hold the key under any name
    [
        ?assertEqual(nomatch, binary:match(term_to_binary(Opts), ?ROOM_KEY))
     || {H, Opts} <- Handlers, H =/= geo_http_locate
    ].

%% {Handler, Opts} for every route of the compiled dispatch.
handlers(Dispatch) ->
    [{H, O} || {_Host, _, Routes} <- Dispatch, {_Path, _, H, O} <- Routes].

%% The supervisor hands all five reconcile settings to geo_reconcile.
supervisor_passes_the_reconcile_keys_test() ->
    Reconcile = #{
        start_delay_ms => 11,
        sweep_interval_ms => 22,
        expiry_ms => 33,
        expiry_tick_ms => 44,
        max_rows => 55
    },
    {ok, {_Flags, Children}} = geo_service_sup:init(#{
        listen => #{ip => {127, 0, 0, 1}, port => 0},
        mongo => #{},
        session => session_cfg(),
        reconcile => Reconcile,
        rate => #{},
        cleanup_delays_ms => [30000, 90000],
        room_janitor => #{idle_ms => 86400000, interval_ms => 600000}
    }),
    [#{start := {geo_reconcile, start_link, [Cfg]}}] =
        [C || #{id := geo_reconcile} = C <- Children],
    ?assertEqual(
        Reconcile,
        maps:with(
            [start_delay_ms, sweep_interval_ms, expiry_ms, expiry_tick_ms, max_rows], Cfg
        )
    ),
    ?assertMatch(
        #{
            xmpp_domain := <<"chaterl.localhost">>,
            muc_domain := <<"muc.chaterl.localhost">>,
            room_owner := <<"nearby-rooms">>
        },
        Cfg
    ).

%% The supervisor hands the admin client, the domain and the delays to geo_account_cleanup
%% (slice 4c-2).
supervisor_passes_the_cleanup_cfg_test() ->
    {ok, {_Flags, Children}} = geo_service_sup:init(#{
        listen => #{ip => {127, 0, 0, 1}, port => 0},
        mongo => #{},
        session => session_cfg(),
        reconcile => #{
            start_delay_ms => 1,
            sweep_interval_ms => 100,
            expiry_ms => 1000,
            expiry_tick_ms => 100,
            max_rows => 100
        },
        rate => #{},
        cleanup_delays_ms => [111, 222],
        room_janitor => #{idle_ms => 86400000, interval_ms => 600000}
    }),
    [#{start := {geo_account_cleanup, start_link, [Cfg]}, restart := permanent}] =
        [C || #{id := geo_account_cleanup} = C <- Children],
    ?assertMatch(
        #{xmpp_domain := <<"chaterl.localhost">>, delays_ms := [111, 222], admin := #{}}, Cfg
    ).

%% The supervisor hands the admin client, the domains, the owner and the timings to geo_room_janitor
%% (slice 4d-1), as a permanent worker right before the HTTP listener.
supervisor_passes_the_janitor_cfg_test() ->
    {ok, {_Flags, Children}} = geo_service_sup:init(#{
        listen => #{ip => {127, 0, 0, 1}, port => 0},
        mongo => #{},
        session => session_cfg(),
        reconcile => #{
            start_delay_ms => 1,
            sweep_interval_ms => 100,
            expiry_ms => 1000,
            expiry_tick_ms => 100,
            max_rows => 100
        },
        rate => #{},
        cleanup_delays_ms => [111, 222],
        room_janitor => #{idle_ms => 333, interval_ms => 444}
    }),
    [#{start := {geo_room_janitor, start_link, [Cfg]}, restart := permanent}] =
        [C || #{id := geo_room_janitor} = C <- Children],
    ?assertMatch(
        #{
            xmpp_domain := <<"chaterl.localhost">>,
            muc_domain := <<"muc.chaterl.localhost">>,
            room_owner := <<"nearby-rooms">>,
            idle_ms := 333,
            interval_ms := 444,
            admin := #{}
        },
        Cfg
    ),
    Ids = [Id || #{id := Id} <- Children],
    ?assertEqual(geo_room_janitor, lists:nth(length(Ids) - 1, Ids)).
