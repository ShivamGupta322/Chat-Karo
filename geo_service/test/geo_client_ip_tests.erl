-module(geo_client_ip_tests).

-include_lib("eunit/include/eunit.hrl").
%% eunit.hrl defines a LET macro too; PropEr's ?LET is the one used below.
-undef(LET).
-include_lib("proper/include/proper.hrl").

-define(TRUSTED, [{{10, 0, 0, 0}, 8}]).
-define(PEER, {{10, 0, 0, 2}, 50000}).
-define(OUTSIDE, {{203, 0, 113, 7}, 50000}).

resolve(Peer, Xff) -> geo_client_ip:resolve(Peer, Xff, ?TRUSTED).

%%% resolve/3 ------------------------------------------------------------------------------

untrusted_peer_ignores_xff_test() ->
    ?assertEqual({203, 0, 113, 7}, resolve(?OUTSIDE, <<"1.2.3.4">>)).

trusted_peer_without_xff_is_the_peer_test() ->
    ?assertEqual({10, 0, 0, 2}, resolve(?PEER, undefined)).

single_hop_test() ->
    ?assertEqual({198, 51, 100, 9}, resolve(?PEER, <<"198.51.100.9">>)).

rightmost_untrusted_hop_wins_test() ->
    ?assertEqual({198, 51, 100, 9}, resolve(?PEER, <<"6.6.6.6, 198.51.100.9">>)).

trusted_hops_are_skipped_test() ->
    ?assertEqual({198, 51, 100, 9}, resolve(?PEER, <<"198.51.100.9, 10.0.0.3">>)).

garbage_to_the_left_is_never_reached_test() ->
    ?assertEqual({198, 51, 100, 9}, resolve(?PEER, <<"garbage, 198.51.100.9">>)).

garbage_at_the_right_stops_at_the_last_trusted_hop_test() ->
    ?assertEqual({10, 0, 0, 2}, resolve(?PEER, <<"198.51.100.9, garbage">>)).

garbage_after_a_trusted_hop_stops_there_test() ->
    ?assertEqual({10, 0, 0, 3}, resolve(?PEER, <<"198.51.100.9, garbage, 10.0.0.3">>)).

all_trusted_gives_the_leftmost_test() ->
    ?assertEqual({10, 0, 0, 3}, resolve(?PEER, <<"10.0.0.3, 10.0.0.4">>)).

no_trusted_proxies_means_the_peer_test() ->
    ?assertEqual(
        {10, 0, 0, 2}, geo_client_ip:resolve(?PEER, <<"198.51.100.9">>, [])
    ).

only_the_rightmost_32_hops_are_examined_test() ->
    Hops = [<<"10.0.0.", (integer_to_binary(N))/binary>> || N <- lists:seq(1, 40)],
    Xff = iolist_to_binary(lists:join(<<", ">>, Hops)),
    %% All trusted: the left-most one examined is the 32nd from the right, 10.0.0.9.
    ?assertEqual({10, 0, 0, 9}, resolve(?PEER, Xff)),
    %% An untrusted address further left than 32 hops is never reached.
    Far = iolist_to_binary(
        lists:join(<<", ">>, [<<"198.51.100.9">> | lists:duplicate(35, <<"10.0.0.7">>)])
    ),
    ?assertEqual({10, 0, 0, 7}, resolve(?PEER, Far)).

port_in_entry_is_invalid_test() ->
    ?assertEqual({10, 0, 0, 2}, resolve(?PEER, <<"198.51.100.9:443">>)).

bracketed_and_zone_entries_are_invalid_test_() ->
    [
        ?_assertEqual({10, 0, 0, 2}, resolve(?PEER, Xff))
     || Xff <- [<<"[2001:db8::1]">>, <<"fe80::1%eth0">>, <<"1.2.3">>, <<"">>, <<",">>, <<" ">>]
    ].

mapped_ipv4_entry_is_ipv4_test() ->
    ?assertEqual({198, 51, 100, 9}, resolve(?PEER, <<"::ffff:198.51.100.9">>)).

ipv6_entry_test() ->
    ?assertEqual(
        {16#2001, 16#db8, 0, 0, 0, 0, 0, 1}, resolve(?PEER, <<"2001:db8::1">>)
    ).

mapped_peer_is_normalised_test() ->
    Peer = {{0, 0, 0, 0, 0, 16#ffff, 16#0a00, 16#0002}, 1},
    ?assertEqual({10, 0, 0, 2}, resolve(Peer, undefined)).

whitespace_and_tabs_are_trimmed_test() ->
    ?assertEqual({198, 51, 100, 9}, resolve(?PEER, <<"  198.51.100.9\t">>)).

bad_peer_is_unknown_test_() ->
    [
        ?_assertEqual(unknown, geo_client_ip:resolve(Peer, <<"1.2.3.4">>, ?TRUSTED))
     || Peer <- [undefined, {}, {not_an_ip, 1}, {{300, 1, 1, 1}, 1}, {{1, 2, 3}, 1}, <<"x">>, 7]
    ].

non_binary_xff_is_ignored_test_() ->
    [
        ?_assertEqual({10, 0, 0, 2}, resolve(?PEER, Xff))
     || Xff <- [42, "198.51.100.9", [<<"198.51.100.9">>], {x}]
    ].

%%% bucket_key/1 ----------------------------------------------------------------------------

bucket_key_ipv4_test() ->
    ?assertEqual(<<4, 198, 51, 100, 9>>, geo_client_ip:bucket_key({198, 51, 100, 9})).

same_slash_64_same_key_test() ->
    A = {16#2001, 16#db8, 1, 2, 3, 4, 5, 6},
    B = {16#2001, 16#db8, 1, 2, 65535, 0, 0, 1},
    ?assertEqual(geo_client_ip:bucket_key(A), geo_client_ip:bucket_key(B)),
    ?assertEqual(<<6, 16#2001:16, 16#db8:16, 1:16, 2:16>>, geo_client_ip:bucket_key(A)).

different_slash_64_different_key_test() ->
    A = {16#2001, 16#db8, 1, 2, 3, 4, 5, 6},
    B = {16#2001, 16#db8, 1, 3, 3, 4, 5, 6},
    ?assertNotEqual(geo_client_ip:bucket_key(A), geo_client_ip:bucket_key(B)).

v4_and_mapped_v6_share_a_key_test() ->
    Mapped = {0, 0, 0, 0, 0, 16#ffff, (198 bsl 8) + 51, (100 bsl 8) + 9},
    ?assertEqual(
        geo_client_ip:bucket_key({198, 51, 100, 9}), geo_client_ip:bucket_key(Mapped)
    ).

bucket_key_of_garbage_test_() ->
    [
        ?_assertEqual(<<"unknown">>, geo_client_ip:bucket_key(X))
     || X <- [unknown, undefined, {1, 2, 3}, {300, 1, 1, 1}, <<"x">>, 5]
    ].

%%% parse_cidrs/1, in_any/2 ------------------------------------------------------------------

empty_list_test_() ->
    [?_assertEqual({ok, []}, geo_client_ip:parse_cidrs(V)) || V <- ["", <<>>, "  ", <<" \t ">>]].

mixed_list_test() ->
    ?assertEqual(
        {ok, [
            {{10, 0, 0, 0}, 8}, {{192, 168, 1, 5}, 32}, {{16#2001, 16#db8, 0, 0, 0, 0, 0, 0}, 32}
        ]},
        geo_client_ip:parse_cidrs("10.0.0.0/8, 192.168.1.5 ,2001:db8::/32")
    ),
    ?assertEqual(
        {ok, [{{16#2001, 16#db8, 0, 0, 0, 0, 0, 1}, 128}]},
        geo_client_ip:parse_cidrs(<<"2001:db8::1">>)
    ).

host_bits_are_masked_test() ->
    ?assertEqual({ok, [{{10, 0, 0, 0}, 8}]}, geo_client_ip:parse_cidrs("10.1.2.3/8")),
    ?assertEqual({ok, [{{172, 16, 0, 0}, 12}]}, geo_client_ip:parse_cidrs("172.31.255.255/12")),
    ?assertEqual(
        {ok, [{{16#2001, 16#db8, 0, 0, 0, 0, 0, 0}, 32}]},
        geo_client_ip:parse_cidrs("2001:db8:ffff::1/32")
    ).

invalid_lists_are_errors_test_() ->
    Many = lists:join(",", ["10.0.0." ++ integer_to_list(N) || N <- lists:seq(1, 33)]),
    [
        ?_assertEqual(error, geo_client_ip:parse_cidrs(V))
     || V <- [
            "0.0.0.0/0",
            "::/0",
            "10.0.0.0/33",
            "2001:db8::/129",
            "10.0.0.0/-1",
            "10.0.0.0/",
            "10.0.0.0/8/8",
            "junk",
            "10.0.0.0/x",
            "10.0.0.1,",
            ",10.0.0.1",
            "10.0.0.1,,10.0.0.2",
            "[::1]",
            "10.0.0.1:80",
            lists:flatten(Many),
            undefined,
            42,
            {1, 2},
            [300]
        ]
    ].

exactly_32_entries_are_fine_test() ->
    Ok = lists:join(",", ["10.0.0." ++ integer_to_list(N) || N <- lists:seq(1, 32)]),
    ?assertMatch({ok, L} when length(L) =:= 32, geo_client_ip:parse_cidrs(lists:flatten(Ok))).

in_any_test() ->
    {ok, Cidrs} = geo_client_ip:parse_cidrs("10.0.0.0/8,192.168.1.5,2001:db8::/32"),
    ?assert(geo_client_ip:in_any({10, 200, 3, 4}, Cidrs)),
    ?assert(geo_client_ip:in_any({192, 168, 1, 5}, Cidrs)),
    ?assertNot(geo_client_ip:in_any({192, 168, 1, 6}, Cidrs)),
    ?assertNot(geo_client_ip:in_any({11, 0, 0, 1}, Cidrs)),
    ?assert(geo_client_ip:in_any({16#2001, 16#db8, 9, 9, 9, 9, 9, 9}, Cidrs)),
    ?assertNot(geo_client_ip:in_any({16#2001, 16#db9, 0, 0, 0, 0, 0, 1}, Cidrs)),
    ?assertNot(geo_client_ip:in_any({10, 0, 0, 1}, [])).

family_mismatch_is_false_not_a_crash_test() ->
    V6Only = [{{16#2001, 16#db8, 0, 0, 0, 0, 0, 0}, 32}],
    V4Only = [{{10, 0, 0, 0}, 8}],
    ?assertNot(geo_client_ip:in_any({10, 0, 0, 1}, V6Only)),
    ?assertNot(geo_client_ip:in_any({16#2001, 16#db8, 0, 0, 0, 0, 0, 1}, V4Only)),
    ?assertNot(geo_client_ip:in_any(unknown, V4Only)),
    ?assertNot(geo_client_ip:in_any({300, 0, 0, 1}, V4Only)).

%%% Totality (PropEr) -----------------------------------------------------------------------

resolve_is_total_property_test_() ->
    {timeout, 120,
        ?_assert(
            proper:quickcheck(prop_total(), [{numtests, 1000}, {to_file, user}]) =:= true
        )}.

prop_total() ->
    ?FORALL(
        {Peer, Xff},
        {
            proper_types:oneof([
                {proper_types:oneof([ip4(), ip6(), proper_types:any()]), proper_types:integer()},
                proper_types:any()
            ]),
            proper_types:oneof([proper_types:binary(), xff_like(), undefined, proper_types:any()])
        },
        begin
            Result = geo_client_ip:resolve(Peer, Xff, ?TRUSTED),
            Key = geo_client_ip:bucket_key(Result),
            is_binary(Key) andalso (Result =:= unknown orelse is_tuple(Result))
        end
    ).

ip4() ->
    proper_types:tuple([proper_types:integer(0, 255) || _ <- lists:seq(1, 4)]).

ip6() ->
    proper_types:tuple([proper_types:integer(0, 65535) || _ <- lists:seq(1, 8)]).

xff_like() ->
    ?LET(
        Parts,
        proper_types:list(proper_types:oneof([ip4(), ip6(), proper_types:binary(), garbage()])),
        iolist_to_binary(lists:join(", ", [part(P) || P <- Parts]))
    ).

garbage() ->
    proper_types:elements([
        <<"garbage">>, <<"">>, <<"::ffff:1.2.3.4">>, <<"1.2.3.4:80">>, <<"[::1]">>
    ]).

part(Ip) when is_tuple(Ip), tuple_size(Ip) =:= 4; is_tuple(Ip), tuple_size(Ip) =:= 8 ->
    list_to_binary(inet:ntoa(Ip));
part(Bin) when is_binary(Bin) ->
    Bin.
