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
