-module(geo_cell_tests).

-include_lib("eunit/include/eunit.hrl").

precision_test_() ->
    [
        ?_assertEqual(7, geo_cell:precision(block)),
        ?_assertEqual(6, geo_cell:precision(neighbourhood)),
        ?_assertEqual(5, geo_cell:precision(area))
    ].

parse_range_accepts_test_() ->
    [
        ?_assertEqual({ok, block}, geo_cell:parse_range(<<"block">>)),
        ?_assertEqual({ok, neighbourhood}, geo_cell:parse_range(<<"neighbourhood">>)),
        ?_assertEqual({ok, area}, geo_cell:parse_range(<<"area">>))
    ].

parse_range_rejects_test_() ->
    [
        ?_assertEqual({error, invalid_range}, geo_cell:parse_range(In))
     || In <- ["block", <<"Block">>, <<>>, block, area, undefined, 7, <<"block ">>]
    ].

from_point_test_() ->
    [
        ?_assertEqual(
            {ok, #{precision => 7, geohash => <<"u4pruyd">>}},
            geo_cell:from_point(57.64911, 10.40744, block)
        ),
        ?_assertEqual(
            {ok, #{precision => 6, geohash => <<"u4pruy">>}},
            geo_cell:from_point(57.64911, 10.40744, neighbourhood)
        ),
        ?_assertEqual(
            {ok, #{precision => 5, geohash => <<"u4pru">>}},
            geo_cell:from_point(57.64911, 10.40744, area)
        )
    ].

from_point_errors_are_bare_atoms_test_() ->
    [
        ?_assertEqual({error, lat_out_of_range}, geo_cell:from_point(91.5, 10.0, block)),
        ?_assertEqual({error, lat_out_of_range}, geo_cell:from_point(<<"x">>, 10.0, block)),
        ?_assertEqual({error, lng_out_of_range}, geo_cell:from_point(10.0, -181.25, area)),
        ?_assertEqual({error, lng_out_of_range}, geo_cell:from_point(10.0, undefined, area))
    ].

parse_cell_test_() ->
    [
        ?_assertEqual(
            {ok, #{precision => 6, geohash => <<"u4pruy">>}}, geo_cell:parse_cell(6, <<"u4pruy">>)
        ),
        ?_assertEqual({error, invalid_cell}, geo_cell:parse_cell(7, <<"u4pruy">>)),
        ?_assertEqual({error, invalid_cell}, geo_cell:parse_cell(4, <<"u4pr">>)),
        ?_assertEqual({error, invalid_cell}, geo_cell:parse_cell(5, <<"u4pra">>)),
        ?_assertEqual({error, invalid_cell}, geo_cell:parse_cell(<<"5">>, <<"u4pru">>)),
        ?_assertEqual({error, invalid_cell}, geo_cell:parse_cell(5, "u4pru"))
    ].

%% ADR-023: geo_room_name owns room names; a cell never becomes a stored location.
removed_functions_not_exported_test_() ->
    {module, geo_cell} = code:ensure_loaded(geo_cell),
    [
        ?_assertNot(erlang:function_exported(geo_cell, F, A))
     || {F, A} <- [{room_id, 1}, {parse_room_id, 1}, {room_jid, 2}, {centre_geojson, 1}]
    ].
