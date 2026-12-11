-module(geo_xmpp_admin_tests).

-include_lib("eunit/include/eunit.hrl").

-define(JID, <<"u0123456789abcdef0123456789abcdef@chaterl.localhost">>).
-define(ADMIN, #{
    url => "http://mongooseim:5551/api/graphql",
    authorization => <<"Basic QWxhZGRpbjpvcGVu">>,
    basic_b64 => <<"QWxhZGRpbjpvcGVu">>,
    password => <<"open">>
}).

%%% Requests -------------------------------------------------------------------------------

register_request_test() ->
    {Url, Headers, ContentType, Body} =
        geo_xmpp_admin:register_request(
            ?ADMIN,
            <<"chaterl.localhost">>,
            <<"u0123456789abcdef0123456789abcdef">>,
            <<"xp1_secret">>
        ),
    ?assertEqual("http://mongooseim:5551/api/graphql", Url),
    ?assertEqual([{"authorization", "Basic QWxhZGRpbjpvcGVu"}], Headers),
    ?assertEqual("application/json", ContentType),
    #{<<"query">> := Query, <<"variables">> := Variables} = json:decode(Body),
    ?assertMatch({_, _}, binary:match(Query, <<"registerUser">>)),
    %% Values travel in variables only: the query is a constant.
    ?assertEqual(nomatch, binary:match(Query, <<"xp1_secret">>)),
    ?assertEqual(nomatch, binary:match(Query, <<"u0123456789abcdef">>)),
    ?assertEqual(nomatch, binary:match(Query, <<"chaterl.localhost">>)),
    ?assertEqual(
        #{
            <<"domain">> => <<"chaterl.localhost">>,
            <<"username">> => <<"u0123456789abcdef0123456789abcdef">>,
            <<"password">> => <<"xp1_secret">>
        },
        Variables
    ).

query_is_a_constant_test() ->
    Query = fun(Localpart, Password) ->
        {_, _, _, Body} = geo_xmpp_admin:register_request(?ADMIN, <<"d">>, Localpart, Password),
        maps:get(<<"query">>, json:decode(Body))
    end,
    ?assertEqual(Query(<<"a">>, <<"b">>), Query(<<"c">>, <<"d">>)).

remove_request_test() ->
    {_Url, Headers, _CT, Body} =
        geo_xmpp_admin:remove_request(
            ?ADMIN, <<"chaterl.localhost">>, <<"u0123456789abcdef0123456789abcdef">>
        ),
    ?assertEqual([{"authorization", "Basic QWxhZGRpbjpvcGVu"}], Headers),
    #{<<"query">> := Query, <<"variables">> := Variables} = json:decode(Body),
    ?assertMatch({_, _}, binary:match(Query, <<"removeUser">>)),
    ?assertEqual(nomatch, binary:match(Query, <<"u0123456789abcdef">>)),
    ?assertEqual(#{<<"user">> => ?JID}, Variables).

%%% parse_register -------------------------------------------------------------------------

register_success_test() ->
    Body = json:encode(#{
        <<"data">> => #{
            <<"account">> => #{
                <<"registerUser">> => #{<<"jid">> => ?JID, <<"message">> => <<"User registered">>}
            }
        }
    }),
    ?assertEqual(ok, parse_register(200, Body)).

register_jid_mismatch_test() ->
    Body = json:encode(#{
        <<"data">> => #{
            <<"account">> => #{<<"registerUser">> => #{<<"jid">> => <<"other@chaterl.localhost">>}}
        }
    }),
    ?assertEqual({error, bad_response}, parse_register(200, Body)).

register_exists_test() ->
    ?assertEqual({error, exists}, parse_register(200, gql_error(<<"exists">>))).

register_limit_test() ->
    ?assertEqual({error, full}, parse_register(200, gql_error(<<"limit_per_domain_exceeded">>))).

register_cannot_register_test() ->
    ?assertEqual({error, rejected}, parse_register(200, gql_error(<<"cannot_register">>))).

register_input_coercion_400_test() ->
    ?assertEqual({error, bad_response}, parse_register(400, gql_error(<<"input_coercion">>))).

register_unauthorized_test() ->
    ?assertEqual({error, unauthorized}, parse_register(401, gql_error(<<"wrong_credentials">>))),
    ?assertEqual({error, unauthorized}, parse_register(401, gql_error(<<"no_permissions">>))).

register_server_error_test() ->
    ?assertEqual({error, unavailable}, parse_register(503, <<"upstream down">>)),
    ?assertEqual({error, unavailable}, parse_register(500, <<>>)).

register_garbage_test() ->
    ?assertEqual({error, bad_response}, parse_register(200, <<"<html>">>)),
    ?assertEqual({error, bad_response}, parse_register(200, <<"[]">>)),
    ?assertEqual({error, bad_response}, parse_register(200, <<"{}">>)),
    ?assertEqual({error, bad_response}, parse_register(200, gql_error(<<"something_else">>))),
    ?assertEqual({error, bad_response}, parse_register(404, <<>>)),
    ?assertEqual({error, bad_response}, parse_register(302, <<>>)).

%%% parse_remove ---------------------------------------------------------------------------

remove_success_test() ->
    Body = json:encode(#{
        <<"data">> => #{<<"account">> => #{<<"removeUser">> => #{<<"jid">> => ?JID}}}
    }),
    ?assertEqual(ok, geo_xmpp_admin:parse_remove(200, iolist_to_binary(Body), ?JID)).

remove_not_allowed_test() ->
    ?assertEqual(
        {error, not_found}, geo_xmpp_admin:parse_remove(200, gql_error(<<"not_allowed">>), ?JID)
    ).

remove_failures_test() ->
    ?assertEqual({error, unauthorized}, geo_xmpp_admin:parse_remove(401, <<>>, ?JID)),
    ?assertEqual({error, unavailable}, geo_xmpp_admin:parse_remove(502, <<>>, ?JID)),
    ?assertEqual({error, bad_response}, geo_xmpp_admin:parse_remove(400, <<>>, ?JID)),
    ?assertEqual({error, bad_response}, geo_xmpp_admin:parse_remove(200, <<"x">>, ?JID)).

%%% helpers --------------------------------------------------------------------------------

parse_register(Status, Body) ->
    geo_xmpp_admin:parse_register(Status, iolist_to_binary(Body), ?JID).

gql_error(Code) ->
    iolist_to_binary(
        json:encode(#{
            <<"errors">> => [
                #{<<"message">> => <<"x">>, <<"extensions">> => #{<<"code">> => Code}}
            ],
            <<"data">> => #{<<"account">> => #{<<"registerUser">> => null}}
        })
    ).

%%% check_password -------------------------------------------------------------------------

check_request_test() ->
    {Url, Headers, ContentType, Body} =
        geo_xmpp_admin:check_password_request(?ADMIN, ?JID, <<"xp1_secret">>),
    ?assertEqual("http://mongooseim:5551/api/graphql", Url),
    ?assertEqual([{"authorization", "Basic QWxhZGRpbjpvcGVu"}], Headers),
    ?assertEqual("application/json", ContentType),
    #{<<"query">> := Query, <<"variables">> := Variables} = json:decode(Body),
    ?assertMatch({_, _}, binary:match(Query, <<"checkPassword">>)),
    %% Only `correct` is selected: the default `message` field would echo the password.
    ?assertMatch({_, _}, binary:match(Query, <<"{ correct }">>)),
    ?assertEqual(nomatch, binary:match(Query, <<"message">>)),
    ?assertEqual(nomatch, binary:match(Query, <<"xp1_secret">>)),
    ?assertEqual(nomatch, binary:match(Query, <<"u0123456789abcdef">>)),
    ?assertEqual(#{<<"user">> => ?JID, <<"password">> => <<"xp1_secret">>}, Variables).

check_query_is_a_constant_test() ->
    Query = fun(Jid, Password) ->
        {_, _, _, Body} = geo_xmpp_admin:check_password_request(?ADMIN, Jid, Password),
        maps:get(<<"query">>, json:decode(Body))
    end,
    ?assertEqual(Query(<<"a">>, <<"b">>), Query(<<"c">>, <<"d">>)).

check_correct_test() ->
    ?assertEqual(ok, parse_check(200, check_body(true))),
    ?assertEqual({error, invalid}, parse_check(200, check_body(false))).

check_user_does_not_exist_test() ->
    Body = json:encode(#{
        <<"errors">> => [
            #{
                <<"message">> => <<"Password xp1_secret for user x does not exist">>,
                <<"extensions">> => #{<<"code">> => <<"user_does_not_exist">>}
            }
        ],
        <<"data">> => #{<<"account">> => #{<<"checkPassword">> => null}}
    }),
    ?assertEqual({error, invalid}, parse_check(200, Body)).

check_bad_response_test() ->
    ?assertEqual({error, bad_response}, parse_check(200, gql_error(<<"something_else">>))),
    ?assertEqual({error, bad_response}, parse_check(200, check_body(<<"true">>))),
    ?assertEqual({error, bad_response}, parse_check(200, check_body(null))),
    ?assertEqual({error, bad_response}, parse_check(200, <<"<html>">>)),
    ?assertEqual({error, bad_response}, parse_check(200, <<"{}">>)),
    ?assertEqual({error, bad_response}, parse_check(400, gql_error(<<"input_coercion">>))),
    ?assertEqual({error, bad_response}, parse_check(302, <<>>)).

check_status_errors_test() ->
    ?assertEqual({error, unauthorized}, parse_check(401, gql_error(<<"wrong_credentials">>))),
    ?assertEqual({error, unavailable}, parse_check(500, <<>>)),
    ?assertEqual({error, unavailable}, parse_check(503, <<"down">>)).

parse_check(Status, Body) ->
    geo_xmpp_admin:parse_check_password(Status, iolist_to_binary(Body)).

check_body(Correct) ->
    json:encode(#{
        <<"data">> => #{<<"account">> => #{<<"checkPassword">> => #{<<"correct">> => Correct}}}
    }).

%%% MUC operations (ADR-020) ----------------------------------------------------------------

-define(ROOM, <<"r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost">>).
-define(OWNER_FULL, <<"nearby-rooms@chaterl.localhost/geo_service">>).
-define(SET_MEMBER_DOC,
    <<"mutation SetMember($room: BareJID!, $user: JID!) { muc { setUserAffiliation(room: $room, user: $user, affiliation: MEMBER) } }">>
).
-define(SET_NONE_DOC,
    <<"mutation SetNone($room: BareJID!, $user: JID!) { muc { setUserAffiliation(room: $room, user: $user, affiliation: NONE) } }">>
).
-define(CREATE_DOC,
    <<"mutation CreateRoom($room: BareJID!, $owner: JID!, $nick: ResourceName!) { muc { createInstantRoom(room: $room, owner: $owner, nick: $nick) { jid } } }">>
).
-define(CONFIGURE_DOC,
    <<"mutation ConfigureRoom($room: BareJID!, $config: MUCRoomConfigInput!) { muc { changeRoomConfiguration(room: $room, config: $config) { public publicList persistent membersOnly anonymous allowPrivateMessages allowQueryUsers allowChangeSubject allowUserInvites mayGetMemberList } } }">>
).
-define(EXIT_DOC,
    <<"mutation ExitRoom($room: BareJID!, $user: FullJID!, $nick: ResourceName!) { muc { exitRoom(room: $room, user: $user, nick: $nick) } }">>
).
-define(CONFIG_JSON,
    <<"{\"public\":false,\"publicList\":false,\"persistent\":true,\"membersOnly\":true,\"anonymous\":true,\"allowPrivateMessages\":false,\"allowQueryUsers\":false,\"allowChangeSubject\":false,\"allowUserInvites\":false,\"mayGetMemberList\":[]}">>
).

decoded({Url, Headers, ContentType, Body}) ->
    ?assertEqual("http://mongooseim:5551/api/graphql", Url),
    ?assertEqual([{"authorization", "Basic QWxhZGRpbjpvcGVu"}], Headers),
    ?assertEqual("application/json", ContentType),
    #{<<"query">> := Query, <<"variables">> := Variables} = json:decode(Body),
    {Query, Variables}.

set_member_request_test() ->
    {Query, Variables} = decoded(geo_xmpp_admin:set_member_request(?ADMIN, ?ROOM, ?JID)),
    ?assertEqual(?SET_MEMBER_DOC, Query),
    ?assertEqual(#{<<"room">> => ?ROOM, <<"user">> => ?JID}, Variables).

set_none_request_test() ->
    {Query, Variables} = decoded(geo_xmpp_admin:set_none_request(?ADMIN, ?ROOM, ?JID)),
    ?assertEqual(?SET_NONE_DOC, Query),
    ?assertEqual([<<"room">>, <<"user">>], lists:sort(maps:keys(Variables))),
    ?assertEqual(#{<<"room">> => ?ROOM, <<"user">> => ?JID}, Variables).

create_room_request_test() ->
    {Query, Variables} = decoded(
        geo_xmpp_admin:create_room_request(?ADMIN, ?ROOM, ?OWNER_FULL, <<"Nearby">>)
    ),
    ?assertEqual(?CREATE_DOC, Query),
    ?assertEqual(
        #{<<"room">> => ?ROOM, <<"owner">> => ?OWNER_FULL, <<"nick">> => <<"Nearby">>}, Variables
    ).

configure_room_request_test() ->
    {Query, Variables} = decoded(geo_xmpp_admin:configure_room_request(?ADMIN, ?ROOM)),
    ?assertEqual(?CONFIGURE_DOC, Query),
    ?assertEqual([<<"config">>, <<"room">>], lists:sort(maps:keys(Variables))),
    ?assertEqual(?ROOM, maps:get(<<"room">>, Variables)),
    ?assertEqual(json:decode(?CONFIG_JSON), maps:get(<<"config">>, Variables)),
    ?assertEqual(json:decode(?CONFIG_JSON), geo_xmpp_admin:room_config()).

exit_room_request_test() ->
    {Query, Variables} = decoded(
        geo_xmpp_admin:exit_room_request(?ADMIN, ?ROOM, ?OWNER_FULL, <<"Nearby">>)
    ),
    ?assertEqual(?EXIT_DOC, Query),
    ?assertEqual(
        #{<<"room">> => ?ROOM, <<"user">> => ?OWNER_FULL, <<"nick">> => <<"Nearby">>}, Variables
    ).

muc_documents_are_constants_test() ->
    %% No value ever lands in a query.
    Queries = [
        element(1, decoded(geo_xmpp_admin:set_member_request(?ADMIN, <<"a@b">>, <<"c@d">>))),
        element(1, decoded(geo_xmpp_admin:set_none_request(?ADMIN, <<"a@b">>, <<"c@d">>))),
        element(
            1, decoded(geo_xmpp_admin:create_room_request(?ADMIN, <<"a@b">>, <<"c@d/e">>, <<"n">>))
        ),
        element(1, decoded(geo_xmpp_admin:configure_room_request(?ADMIN, <<"a@b">>))),
        element(
            1, decoded(geo_xmpp_admin:exit_room_request(?ADMIN, <<"a@b">>, <<"c@d/e">>, <<"n">>))
        )
    ],
    [?assertEqual(nomatch, binary:match(Q, <<"a@b">>)) || Q <- Queries].

muc_ok(Op, Result) ->
    iolist_to_binary(json:encode(#{<<"data">> => #{<<"muc">> => #{Op => Result}}})).

muc_error(Code) ->
    iolist_to_binary(
        json:encode(#{
            <<"errors">> => [
                #{<<"message">> => <<"x">>, <<"extensions">> => #{<<"code">> => Code}}
            ],
            <<"data">> => #{<<"muc">> => null}
        })
    ).

%% 401/503/400/non-JSON answers shared by every MUC parser.
common_failures(Parse) ->
    [
        ?_assertEqual({error, unauthorized}, Parse(401, muc_error(<<"wrong_credentials">>))),
        ?_assertEqual({error, unavailable}, Parse(503, <<"upstream down">>)),
        ?_assertEqual({error, unavailable}, Parse(500, <<>>)),
        ?_assertEqual({error, bad_response}, Parse(400, muc_error(<<"input_coercion">>))),
        ?_assertEqual({error, bad_response}, Parse(404, <<>>)),
        ?_assertEqual({error, bad_response}, Parse(200, <<"<html>">>)),
        ?_assertEqual({error, bad_response}, Parse(200, <<"[]">>)),
        ?_assertEqual({error, bad_response}, Parse(200, <<"{}">>)),
        ?_assertEqual({error, bad_response}, Parse(200, muc_error(<<"something_else">>)))
    ].

parse_set_member_test_() ->
    Parse = fun geo_xmpp_admin:parse_set_member/2,
    [
        ?_assertEqual(ok, Parse(200, muc_ok(<<"setUserAffiliation">>, <<"User affiliation set">>))),
        ?_assertEqual({error, room_not_found}, Parse(200, muc_error(<<"room_not_found">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_ok(<<"setUserAffiliation">>, null))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_error(<<"not_allowed">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_error(<<"cannot_modify">>)))
        | common_failures(Parse)
    ].

parse_set_none_test_() ->
    Parse = fun geo_xmpp_admin:parse_set_none/2,
    [
        ?_assertEqual(ok, Parse(200, muc_ok(<<"setUserAffiliation">>, <<"User affiliation set">>))),
        ?_assertEqual({error, room_not_found}, Parse(200, muc_error(<<"room_not_found">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_ok(<<"setUserAffiliation">>, null))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_error(<<"not_allowed">>)))
        | common_failures(Parse)
    ].

parse_create_room_test_() ->
    Parse = fun(Status, Body) -> geo_xmpp_admin:parse_create_room(Status, Body, ?ROOM) end,
    [
        ?_assertEqual(ok, Parse(200, muc_ok(<<"createInstantRoom">>, #{<<"jid">> => ?ROOM}))),
        %% a different jid is not the room we asked for
        ?_assertEqual(
            {error, bad_response},
            Parse(200, muc_ok(<<"createInstantRoom">>, #{<<"jid">> => <<"r_other@muc.x">>}))
        ),
        ?_assertEqual({error, owner_missing}, Parse(200, muc_error(<<"user_not_found">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_error(<<"room_not_found">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_error(<<"internal">>)))
        | common_failures(Parse)
    ].

parse_configure_room_test_() ->
    Parse = fun geo_xmpp_admin:parse_configure_room/2,
    Config = geo_xmpp_admin:room_config(),
    Flip = fun(Key) -> Config#{Key => not maps:get(Key, Config)} end,
    FlippedKeys = [
        <<"public">>,
        <<"publicList">>,
        <<"persistent">>,
        <<"membersOnly">>,
        <<"anonymous">>,
        <<"allowPrivateMessages">>,
        <<"allowQueryUsers">>,
        <<"allowChangeSubject">>,
        <<"allowUserInvites">>
    ],
    [
        ?_assertEqual(ok, Parse(200, muc_ok(<<"changeRoomConfiguration">>, Config))),
        ?_assertEqual({error, room_not_found}, Parse(200, muc_error(<<"room_not_found">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_error(<<"not_allowed">>))),
        %% a missing field and a non-empty member list are mismatches too
        ?_assertEqual(
            {error, bad_response},
            Parse(
                200, muc_ok(<<"changeRoomConfiguration">>, maps:remove(<<"membersOnly">>, Config))
            )
        ),
        ?_assertEqual(
            {error, bad_response},
            Parse(
                200,
                muc_ok(<<"changeRoomConfiguration">>, Config#{<<"mayGetMemberList">> => [<<"o">>]})
            )
        )
    ] ++
        [
            ?_assertEqual(
                {error, bad_response}, Parse(200, muc_ok(<<"changeRoomConfiguration">>, Flip(Key)))
            )
         || Key <- FlippedKeys
        ] ++ common_failures(Parse).

parse_exit_room_test_() ->
    Parse = fun geo_xmpp_admin:parse_exit_room/2,
    [
        ?_assertEqual(ok, Parse(200, muc_ok(<<"exitRoom">>, <<"Exit room request sent">>))),
        ?_assertEqual({error, room_not_found}, Parse(200, muc_error(<<"room_not_found">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_ok(<<"exitRoom">>, null)))
        | common_failures(Parse)
    ].

parse_delete_room_test_() ->
    Parse = fun geo_xmpp_admin:parse_delete_room/2,
    [
        ?_assertEqual(ok, Parse(200, muc_ok(<<"deleteRoom">>, <<"Room removed successfully">>))),
        ?_assertEqual({error, room_not_found}, Parse(200, muc_error(<<"room_not_found">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_ok(<<"deleteRoom">>, null)))
        | common_failures(Parse)
    ].

delete_room_request_test() ->
    {_Url, _Headers, "application/json", Body} =
        geo_xmpp_admin:delete_room_request(?ADMIN, ?ROOM),
    #{<<"query">> := Query, <<"variables">> := Vars} = json:decode(Body),
    ?assertNotEqual(nomatch, binary:match(Query, <<"deleteRoom(room: $room, reason: $reason)">>)),
    ?assertEqual(#{<<"room">> => ?ROOM, <<"reason">> => <<"idle">>}, Vars).

%%% Read queries (ADR-022) ------------------------------------------------------------------

-define(LIST_ROOMS_DOC, <<
    "query ListRooms($mucDomain: DomainName!, $from: JID!) "
    "{ muc { listRooms(mucDomain: $mucDomain, from: $from) { rooms { jid } } } }"
>>).
-define(LIST_MEMBERS_DOC, <<
    "query ListAffiliations($room: BareJID!) "
    "{ muc { listRoomAffiliations(room: $room) { jid affiliation } } }"
>>).
-define(LIST_OCCUPANTS_DOC, <<
    "query ListOccupants($room: BareJID!) { muc { listRoomUsers(room: $room) { jid } } }"
>>).
-define(OWNER_BARE, <<"nearby-rooms@chaterl.localhost">>).

list_rooms_request_test() ->
    {Query, Variables} = decoded(
        geo_xmpp_admin:list_rooms_request(?ADMIN, <<"muc.chaterl.localhost">>, ?OWNER_BARE)
    ),
    ?assertEqual(?LIST_ROOMS_DOC, Query),
    ?assertEqual(
        #{<<"mucDomain">> => <<"muc.chaterl.localhost">>, <<"from">> => ?OWNER_BARE}, Variables
    ).

list_members_request_test() ->
    {Query, Variables} = decoded(geo_xmpp_admin:list_members_request(?ADMIN, ?ROOM)),
    ?assertEqual(?LIST_MEMBERS_DOC, Query),
    ?assertEqual(#{<<"room">> => ?ROOM}, Variables).

list_occupants_request_test() ->
    {Query, Variables} = decoded(geo_xmpp_admin:list_occupants_request(?ADMIN, ?ROOM)),
    ?assertEqual(?LIST_OCCUPANTS_DOC, Query),
    ?assertEqual(#{<<"room">> => ?ROOM}, Variables).

list_documents_are_constants_test() ->
    Queries = [
        element(1, decoded(geo_xmpp_admin:list_rooms_request(?ADMIN, <<"a@b">>, <<"c@d">>))),
        element(1, decoded(geo_xmpp_admin:list_members_request(?ADMIN, <<"a@b">>))),
        element(1, decoded(geo_xmpp_admin:list_occupants_request(?ADMIN, <<"a@b">>)))
    ],
    [?assertEqual(nomatch, binary:match(Q, <<"a@b">>)) || Q <- Queries].

rooms_ok(Rooms) ->
    muc_ok(<<"listRooms">>, #{<<"rooms">> => Rooms}).

parse_list_rooms_test_() ->
    Parse = fun geo_xmpp_admin:parse_list_rooms/2,
    [
        ?_assertEqual(
            {ok, [?ROOM, <<"lobby@muc.chaterl.localhost">>]},
            Parse(
                200,
                rooms_ok([
                    #{<<"jid">> => ?ROOM}, #{<<"jid">> => <<"lobby@muc.chaterl.localhost">>}
                ])
            )
        ),
        ?_assertEqual({ok, []}, Parse(200, rooms_ok([]))),
        ?_assertEqual({ok, []}, Parse(200, rooms_ok(null))),
        ?_assertEqual({error, bad_response}, Parse(200, rooms_ok([#{<<"title">> => <<"x">>}]))),
        ?_assertEqual({error, bad_response}, Parse(200, rooms_ok([#{<<"jid">> => null}]))),
        ?_assertEqual({error, bad_response}, Parse(200, rooms_ok([<<"x">>]))),
        ?_assertEqual({error, bad_response}, Parse(200, rooms_ok(<<"x">>))),
        ?_assertEqual({error, bad_response}, Parse(200, muc_ok(<<"listRooms">>, null)))
        | common_failures(Parse)
    ].

member(Jid, Aff) ->
    #{<<"jid">> => Jid, <<"affiliation">> => Aff}.

parse_list_members_test_() ->
    Parse = fun geo_xmpp_admin:parse_list_members/2,
    Ok = fun(Affs) -> muc_ok(<<"listRoomAffiliations">>, Affs) end,
    Other = <<"u1123456789abcdef0123456789abcdef@chaterl.localhost">>,
    [
        ?_assertEqual(
            {ok, [?JID]},
            Parse(
                200,
                Ok([
                    member(?OWNER_BARE, <<"OWNER">>),
                    member(<<"a@chaterl.localhost">>, <<"ADMIN">>),
                    member(<<"b@chaterl.localhost">>, <<"OUTCAST">>),
                    member(?JID, <<"MEMBER">>)
                ])
            )
        ),
        ?_assertEqual(
            {ok, [?JID, Other]},
            Parse(
                200,
                Ok([
                    member(?JID, <<"MEMBER">>),
                    member(Other, <<"MEMBER">>),
                    member(?JID, <<"MEMBER">>)
                ])
            )
        ),
        ?_assertEqual({ok, []}, Parse(200, Ok([]))),
        ?_assertEqual({error, room_not_found}, Parse(200, muc_error(<<"room_not_found">>))),
        ?_assertEqual({error, bad_response}, Parse(200, Ok([#{<<"jid">> => ?JID}]))),
        ?_assertEqual({error, bad_response}, Parse(200, Ok([member(null, <<"MEMBER">>)]))),
        ?_assertEqual({error, bad_response}, Parse(200, Ok([member(?JID, null)]))),
        ?_assertEqual({error, bad_response}, Parse(200, Ok([<<"x">>]))),
        ?_assertEqual({error, bad_response}, Parse(200, Ok(null)))
        | common_failures(Parse)
    ].

parse_list_occupants_test_() ->
    Parse = fun geo_xmpp_admin:parse_list_occupants/2,
    Ok = fun(Users) -> muc_ok(<<"listRoomUsers">>, Users) end,
    Other = <<"u1123456789abcdef0123456789abcdef@chaterl.localhost">>,
    Occ = fun(Jid) -> #{<<"jid">> => Jid} end,
    [
        ?_assertEqual(
            {ok, [?JID, Other]},
            Parse(
                200,
                Ok([
                    Occ(<<?JID/binary, "/web-1">>),
                    Occ(<<?JID/binary, "/web-2">>),
                    Occ(<<Other/binary, "/x">>)
                ])
            )
        ),
        ?_assertEqual({ok, [?JID]}, Parse(200, Ok([Occ(?JID)]))),
        ?_assertEqual({ok, []}, Parse(200, Ok([]))),
        ?_assertEqual({error, bad_response}, Parse(200, Ok([Occ(null), Occ(?JID)]))),
        ?_assertEqual({error, bad_response}, Parse(200, Ok([#{<<"nick">> => <<"x">>}]))),
        ?_assertEqual({error, bad_response}, Parse(200, Ok(null))),
        ?_assertEqual({error, room_not_found}, Parse(200, muc_error(<<"room_not_found">>)))
        | common_failures(Parse)
    ].
