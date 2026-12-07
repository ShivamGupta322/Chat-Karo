%% Oracle values were computed independently (Node haversine, R = 6371008.8 m), not with the
%% code under test. Cells: A u4pruyd, B u4pruye (A's east neighbour), C gcpvj0d (London).
-module(geo_move_tests).

-include_lib("eunit/include/eunit.hrl").
%% eunit.hrl defines a LET macro too; PropEr's ?LET is the one used below.
-undef(LET).
-include_lib("proper/include/proper.hrl").

-define(A, <<"u4pruyd">>).
-define(B, <<"u4pruye">>).
-define(C, <<"gcpvj0d">>).
-define(A_CENTRE, {57.64869689941406, 10.407485961914062}).
-define(B_CENTRE, {57.64869689941406, 10.408859252929688}).
-define(C_CENTRE, {51.50733947753906, -0.1284027099609375}).
-define(PARAMS, #{max_speed_mps => 100, reset_after_ms => 3600000}).
-define(PROP_TESTS, 500).

%%% Oracles --------------------------------------------------------------------------------

centres_are_the_oracle_centres_test() ->
    ?assertEqual({ok, ?A_CENTRE}, geohash:centre(?A)),
    ?assertEqual({ok, ?B_CENTRE}, geohash:centre(?B)),
    ?assertEqual({ok, ?C_CENTRE}, geohash:centre(?C)).

distance_a_b_test() ->
    ?assert(abs(geo_move:distance_m(?A_CENTRE, ?B_CENTRE) - 81.71) < 0.05).

distance_a_c_test() ->
    ?assert(abs(geo_move:distance_m(?A_CENTRE, ?C_CENTRE) - 960978) < 50).

distance_same_point_test() ->
    ?assertEqual(0.0, geo_move:distance_m(?A_CENTRE, ?A_CENTRE)).

distance_antipodal_is_finite_test() ->
    D = geo_move:distance_m({0.0, 0.0}, {0.0, 180.0}),
    ?assert(abs(D - 20015115) < 100).

diagonals_test_() ->
    [
        ?_assert(abs(geo_move:diagonal_m(7) - 215.95) < 0.01),
        ?_assert(abs(geo_move:diagonal_m(6) - 1365.82) < 0.01),
        ?_assert(abs(geo_move:diagonal_m(5) - 6910.55) < 0.01)
    ].

diagonals_shrink_with_precision_test() ->
    Ds = [geo_move:diagonal_m(P) || P <- lists:seq(1, 12)],
    ?assertEqual(Ds, lists:reverse(lists:sort(Ds))),
    ?assert(lists:all(fun(D) -> D > 0 end, Ds)).

diagonal_invalid_precision_crashes_test_() ->
    [?_assertError(function_clause, geo_move:diagonal_m(P)) || P <- [0, 13, a]].

%%% Verdicts (100 m/s, 1 h) -----------------------------------------------------------------

no_previous_is_ok_test() ->
    ?assertEqual(ok, geo_move:verdict(none, ?C, 0, ?PARAMS)).

same_cell_is_ok_at_once_test() ->
    ?assertEqual(ok, geo_move:verdict({?A, 1000}, ?A, 1000, ?PARAMS)).

adjacent_cell_is_ok_at_once_test() ->
    ?assertEqual(ok, geo_move:verdict({?A, 1000}, ?B, 1000, ?PARAMS)).

all_eight_neighbours_ok_at_once_test() ->
    {ok, Nbs} = geohash:neighbours(?A),
    ?assertEqual(8, map_size(Nbs)),
    [
        ?assertEqual(ok, geo_move:verdict({?A, 0}, Nb, 0, ?PARAMS))
     || Nb <- maps:values(Nbs)
    ].

four_cells_east_needs_time_test() ->
    Far = lists:foldl(
        fun(_, H) ->
            {ok, N} = geohash:neighbour(H, e),
            N
        end,
        ?A,
        lists:seq(1, 4)
    ),
    %% 326.85 m centre to centre, 110.9 m beyond the 215.95 m allowance: 1.109 s at 100 m/s.
    ?assertEqual({reject, 109}, geo_move:verdict({?A, 0}, Far, 1000, ?PARAMS)),
    ?assertEqual(ok, geo_move:verdict({?A, 0}, Far, 1200, ?PARAMS)).

a_to_c_rejected_until_the_reset_test() ->
    %% Excess 960 762 m at 100 m/s is 9 607 s: longer than the 1 h reset, so the reset decides.
    ?assertEqual({reject, 3595000}, geo_move:verdict({?A, 0}, ?C, 5000, ?PARAMS)),
    ?assertEqual(ok, geo_move:verdict({?A, 0}, ?C, 3600000, ?PARAMS)),
    ?assertEqual({reject, 1}, geo_move:verdict({?A, 0}, ?C, 3599999, ?PARAMS)).

a_to_c_wait_never_exceeds_reset_test() ->
    {reject, Wait} = geo_move:verdict({?A, 0}, ?C, 0, ?PARAMS),
    ?assertEqual(3600000, Wait).

faster_limit_shortens_the_wait_test() ->
    %% 1000 m/s: 960.76 km takes 960.8 s.
    {reject, Wait} = geo_move:verdict(
        {?A, 0}, ?C, 0, #{max_speed_mps => 1000, reset_after_ms => 3600000}
    ),
    ?assert(abs(Wait - 960762) =< 2).

antimeridian_neighbours_ok_at_once_test() ->
    {ok, West} = geohash:encode(0, 179.9995, 7),
    {ok, East} = geohash:encode(0, -179.9995, 7),
    ?assertEqual(ok, geo_move:verdict({West, 0}, East, 0, ?PARAMS)).

across_the_pole_neighbours_ok_test() ->
    {ok, One} = geohash:encode(89.999, 0, 7),
    {ok, Other} = geohash:encode(89.999, 180, 7),
    ?assertEqual({<<"upbpbpb">>, <<"zzzzzzz">>}, {One, Other}),
    %% Centres 152.70 m apart over the pole (independent haversine), inside the allowance.
    {ok, C1} = geohash:centre(One),
    {ok, C2} = geohash:centre(Other),
    ?assert(abs(geo_move:distance_m(C1, C2) - 152.70) < 0.05),
    ?assertEqual(ok, geo_move:verdict({One, 0}, Other, 0, ?PARAMS)),
    ?assertEqual(ok, geo_move:verdict({One, 0}, Other, 1000, ?PARAMS)).

mixed_precision_uses_the_mean_allowance_test() ->
    %% A (p7) to the centres of two p5 cells: 2378.8 m (u4prv) and 3825.7 m (u4prg). The
    %% allowance is (215.95 + 6910.55) / 2 = 3563.25 m: not the p7 value alone (u4prv would be
    %% rejected) and not the p5 value alone (u4prg would pass).
    ?assertEqual(ok, geo_move:verdict({?A, 0}, <<"u4prv">>, 0, ?PARAMS)),
    {reject, Wait} = geo_move:verdict({?A, 0}, <<"u4prg">>, 0, ?PARAMS),
    %% 262.44 m beyond the allowance at 100 m/s.
    ?assert(abs(Wait - 2625) =< 5),
    ?assertEqual(ok, geo_move:verdict({?A, 0}, <<"u4prg">>, 2700, ?PARAMS)),
    %% and symmetric
    ?assertEqual(ok, geo_move:verdict({<<"u4prv">>, 0}, ?A, 0, ?PARAMS)),
    ?assertMatch({reject, _}, geo_move:verdict({<<"u4prg">>, 0}, ?A, 0, ?PARAMS)).

negative_dt_counts_as_zero_test() ->
    ?assertEqual(
        geo_move:verdict({?A, 5000}, ?C, 5000, ?PARAMS),
        geo_move:verdict({?A, 5000}, ?C, 0, ?PARAMS)
    ),
    ?assertEqual(ok, geo_move:verdict({?A, 5000}, ?B, 0, ?PARAMS)).

negative_monotonic_times_work_test() ->
    Base = -576460750274,
    ?assertEqual({reject, 3595000}, geo_move:verdict({?A, Base}, ?C, Base + 5000, ?PARAMS)),
    ?assertEqual(ok, geo_move:verdict({?A, Base}, ?C, Base + 3600000, ?PARAMS)).

invalid_previous_fails_open_test_() ->
    [
        ?_assertEqual(ok, geo_move:verdict({Prev, 0}, ?C, 0, ?PARAMS))
     || Prev <- [<<>>, <<"a">>, <<"!!!">>, <<"u4pruydxxxxxxx">>, <<"u4prUyd">>, not_a_binary, 7]
    ].

invalid_new_fails_open_test_() ->
    [
        ?_assertEqual(ok, geo_move:verdict({?A, 0}, New, 0, ?PARAMS))
     || New <- [<<>>, <<"a">>, <<"!!!">>, <<"u4pruydxxxxxxx">>, not_a_binary, 7]
    ].

malformed_previous_tuple_fails_open_test_() ->
    [
        ?_assertEqual(ok, geo_move:verdict(Prev, ?C, 0, ?PARAMS))
     || Prev <- [{?A, not_an_integer}, {?A}, some_atom, {?A, 1, 2}]
    ].

%%% Properties -----------------------------------------------------------------------------

symmetry_property_test_() -> run(prop_symmetry()).
monotonic_in_dt_property_test_() -> run(prop_monotonic()).
ok_after_wait_property_test_() -> run(prop_ok_after_wait()).
wait_is_bounded_property_test_() -> run(prop_wait_bounded()).
total_property_test_() -> run(prop_total()).

run(Prop) ->
    {timeout, 120,
        ?_assert(
            proper:quickcheck(Prop, [{numtests, ?PROP_TESTS}, {to_file, user}]) =:= true
        )}.

%% A valid geohash of precision 5..7 anywhere on earth.
cell() ->
    ?LET(
        {Lat, Lng, P},
        {
            proper_types:float(-90.0, 90.0),
            proper_types:float(-180.0, 180.0),
            proper_types:integer(5, 7)
        },
        begin
            {ok, H} = geohash:encode(Lat, Lng, P),
            H
        end
    ).

%% Mostly nearby cells: a random cell and a few steps from it.
near_pair() ->
    ?LET(
        {Cell, Dirs},
        {cell(), proper_types:list(proper_types:elements([n, ne, e, se, s, sw, w, nw]))},
        {Cell, step(Cell, lists:sublist(Dirs, 12))}
    ).

step(Cell, []) ->
    Cell;
step(Cell, [Dir | Rest]) ->
    case geohash:neighbour(Cell, Dir) of
        {ok, Next} -> step(Next, Rest);
        {error, _} -> Cell
    end.

dt() -> proper_types:integer(0, 4000000).

prop_symmetry() ->
    ?FORALL(
        {X, Y, Dt},
        {cell(), cell(), dt()},
        geo_move:verdict({X, 0}, Y, Dt, ?PARAMS) =:= geo_move:verdict({Y, 0}, X, Dt, ?PARAMS)
    ).

prop_monotonic() ->
    ?FORALL(
        {{X, Y}, Dt1, Extra},
        {near_pair(), dt(), proper_types:integer(0, 4000000)},
        case geo_move:verdict({X, 0}, Y, Dt1, ?PARAMS) of
            ok -> geo_move:verdict({X, 0}, Y, Dt1 + Extra, ?PARAMS) =:= ok;
            {reject, _} -> true
        end
    ).

prop_ok_after_wait() ->
    ?FORALL(
        {X, Y, Dt},
        {cell(), cell(), dt()},
        case geo_move:verdict({X, 0}, Y, Dt, ?PARAMS) of
            ok -> true;
            {reject, Wait} -> geo_move:verdict({X, 0}, Y, Dt + Wait, ?PARAMS) =:= ok
        end
    ).

prop_wait_bounded() ->
    ?FORALL(
        {X, Y, Dt},
        {cell(), cell(), dt()},
        case geo_move:verdict({X, 0}, Y, Dt, ?PARAMS) of
            ok -> true;
            {reject, Wait} -> Wait >= 1 andalso Wait =< 3600000 - Dt
        end
    ).

prop_total() ->
    ?FORALL(
        {X, Y, Now, At},
        {cell(), cell(), proper_types:integer(), proper_types:integer()},
        case geo_move:verdict({X, At}, Y, Now, ?PARAMS) of
            ok -> true;
            {reject, Wait} -> is_integer(Wait) andalso Wait >= 1
        end
    ).
