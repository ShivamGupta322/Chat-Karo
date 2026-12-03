-module(geo_room_name_tests).

-include_lib("eunit/include/eunit.hrl").
%% eunit.hrl defines a LET macro too; it is not used here.
-undef(LET).
-include_lib("proper/include/proper.hrl").

-define(KEY, <<"test-room-name-key-0123456789abcdef">>).
-define(OTHER_KEY, <<"other-room-name-key-0123456789abcdef">>).
-define(MUC, <<"muc.chaterl.localhost">>).
-define(GOOD, <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>).

cell(Hash) -> #{precision => byte_size(Hash), geohash => Hash}.

vectors_test_() ->
    [
        ?_assertEqual(
            <<"r_nbb4vyrjjtcyurctiqll4i5p6l">>, geo_room_name:room_id(?KEY, cell(<<"u4pruyd">>))
        ),
        ?_assertEqual(
            <<"r_jamvwvbtr7auaq5khghvmatyiy">>, geo_room_name:room_id(?KEY, cell(<<"u4pruye">>))
        ),
        ?_assertEqual(
            <<"r_onaamr6ecnpwtuts625b2ua4c7">>, geo_room_name:room_id(?KEY, cell(<<"u4pruy">>))
        ),
        ?_assertEqual(
            <<"r_45xdkaaa6qptueekayrrugkwqy">>, geo_room_name:room_id(?KEY, cell(<<"u4pru">>))
        ),
        ?_assertEqual(
            <<"r_4zmsruc67x233rzexdoouhkktv">>,
            geo_room_name:room_id(?OTHER_KEY, cell(<<"u4pruyd">>))
        )
    ].

room_jid_test() ->
    ?assertEqual(
        <<"r_nbb4vyrjjtcyurctiqll4i5p6l@muc.chaterl.localhost">>,
        geo_room_name:room_jid(?KEY, cell(<<"u4pruyd">>), ?MUC)
    ).

is_room_id_accepts_test_() ->
    [
        ?_assert(geo_room_name:is_room_id(?GOOD)),
        ?_assert(geo_room_name:is_room_id(<<"r_abcdefghijklmnopqrstuvwxyz">>)),
        ?_assert(geo_room_name:is_room_id(<<"r_22222222223333333333444444">>)),
        ?_assert(geo_room_name:is_room_id(<<"r_77777777777777777777777777">>))
    ].

is_room_id_rejects_test_() ->
    Valid = <<"abcdefghijklmnopqrstuvwxyz">>,
    [
        ?_assertNot(geo_room_name:is_room_id(In))
     || In <- [
            <<"g7_u4pruyd">>,
            <<"lobby">>,
            <<>>,
            <<"r_">>,
            <<"r_abcdefghijklmnopqrstuvwxy">>,
            <<"r_abcdefghijklmnopqrstuvwxyza">>,
            <<"r_ABCDEFGHIJKLMNOPQRSTUVWXYZ">>,
            <<"r_abcdefghijklmnopqrstuvwxY">>,
            <<"r_0bcdefghijklmnopqrstuvwxyz">>,
            <<"r_1bcdefghijklmnopqrstuvwxyz">>,
            <<"r_8bcdefghijklmnopqrstuvwxyz">>,
            <<"r_9bcdefghijklmnopqrstuvwxyz">>,
            <<"r_abcdefghijklmnopqrstuvwx-z">>,
            <<"r-abcdefghijklmnopqrstuvwxyz">>,
            <<"R_abcdefghijklmnopqrstuvwxyz">>,
            <<"r_", Valid/binary, 0>>,
            <<"r_", Valid/binary, "\n">>,
            "r_abcdefghijklmnopqrstuvwxyz",
            undefined,
            42,
            {r_, Valid},
            [?GOOD]
        ]
    ].

is_room_jid_accepts_test() ->
    ?assert(geo_room_name:is_room_jid(<<(?GOOD)/binary, "@muc.chaterl.localhost">>, ?MUC)).

is_room_jid_rejects_test_() ->
    [
        ?_assertNot(geo_room_name:is_room_jid(In, ?MUC))
     || In <- [
            <<(?GOOD)/binary, "@muc.evil">>,
            <<(?GOOD)/binary, "@mucXchaterl.localhost">>,
            <<(?GOOD)/binary, "@MUC.chaterl.localhost">>,
            <<(?GOOD)/binary, "@muc.chaterl.localhost/res">>,
            ?GOOD,
            <<(?GOOD)/binary, "@muc.chaterl.localhost@muc.chaterl.localhost">>,
            <<(?GOOD)/binary, "@@muc.chaterl.localhost">>,
            <<"lobby@muc.chaterl.localhost">>,
            <<"g7_u4pruyd@muc.chaterl.localhost">>,
            <<"@muc.chaterl.localhost">>,
            undefined,
            "r_x@muc.chaterl.localhost"
        ]
    ].

%%% Properties --------------------------------------------------------------------------------

geohash_char() -> elements("0123456789bcdefghjkmnpqrstuvwxyz").

hash() ->
    ?LET(
        {Prec, Chars},
        {elements([5, 6, 7]), vector(7, geohash_char())},
        list_to_binary(lists:sublist(Chars, Prec))
    ).

key() -> ?LET(S, vector(32, choose($a, $z)), list_to_binary(S)).

props_test_() ->
    {timeout, 60, fun() ->
        ?assert(proper:quickcheck(prop_format(), [{numtests, 300}, {to_file, user}])),
        ?assert(proper:quickcheck(prop_stable(), [{numtests, 200}, {to_file, user}])),
        ?assert(proper:quickcheck(prop_distinct_cells(), [{numtests, 300}, {to_file, user}])),
        ?assert(proper:quickcheck(prop_distinct_precision(), [{numtests, 200}, {to_file, user}])),
        ?assert(proper:quickcheck(prop_key_sensitive(), [{numtests, 200}, {to_file, user}]))
    end}.

prop_format() ->
    ?FORALL(
        {K, H},
        {key(), hash()},
        begin
            Id = geo_room_name:room_id(K, cell(H)),
            byte_size(Id) =:= 28 andalso geo_room_name:is_room_id(Id) andalso
                re:run(Id, "^r_[a-z2-7]{26}$", [{capture, none}]) =:= match
        end
    ).

prop_stable() ->
    ?FORALL(
        {K, H},
        {key(), hash()},
        geo_room_name:room_id(K, cell(H)) =:= geo_room_name:room_id(K, cell(H))
    ).

prop_distinct_cells() ->
    ?FORALL(
        {K, H1, H2},
        {key(), hash(), hash()},
        ?IMPLIES(
            H1 =/= H2,
            geo_room_name:room_id(K, cell(H1)) =/= geo_room_name:room_id(K, cell(H2))
        )
    ).

%% A p7 cell and its p6 and p5 prefixes are three different rooms.
prop_distinct_precision() ->
    ?FORALL(
        {K, H},
        {key(), ?LET(C, vector(7, geohash_char()), list_to_binary(C))},
        begin
            <<P5:5/binary, _/binary>> = H,
            <<P6:6/binary, _/binary>> = H,
            Ids = [geo_room_name:room_id(K, cell(X)) || X <- [H, P6, P5]],
            length(lists:usort(Ids)) =:= 3
        end
    ).

prop_key_sensitive() ->
    ?FORALL(
        {K1, K2, H},
        {key(), key(), hash()},
        ?IMPLIES(
            K1 =/= K2,
            geo_room_name:room_id(K1, cell(H)) =/= geo_room_name:room_id(K2, cell(H))
        )
    ).
