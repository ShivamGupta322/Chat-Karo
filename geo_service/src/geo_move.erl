%% Pure impossible-jump arithmetic (ADR-026). The inputs are cell identities (geohashes) and
%% times; the result is a verdict. No coordinate is taken or returned: the cell centres are
%% derived inside verdict/4 (geohash:centre/1) and dropped. No logging, no processes; errors are
%% atoms only, and every function is total for any binary input.
%%
%% A client that moves from cell P to cell N after Dt ms is plausible when the distance beyond
%% the quantisation allowance (half the sum of the two cell diagonals, because a user can stand
%% anywhere in a cell) can be covered at the allowed speed. Checks are skipped when the last
%% accepted locate is at least reset_after_ms old (flights, a phone that was switched off).
-module(geo_move).

-export([verdict/4, distance_m/2, diagonal_m/1]).
-export_type([params/0]).

%% Mean earth radius in metres (IUGG), as in the test oracles.
-define(R, 6371008.8).

-type params() :: #{max_speed_mps := pos_integer(), reset_after_ms := pos_integer()}.

%% Prev is the user's last accepted cell and the monotonic ms of that accept. `ok`, or
%% `{reject, WaitMs}`: the time after which the same move passes (never more than the reset).
-spec verdict(
    Prev :: none | {geohash:geohash(), integer()},
    New :: geohash:geohash(),
    NowMs :: integer(),
    params()
) -> ok | {reject, WaitMs :: pos_integer()}.
verdict(none, _New, _NowMs, _Params) ->
    ok;
verdict({PrevHash, AcceptedMs}, New, NowMs, #{max_speed_mps := Speed, reset_after_ms := Reset}) when
    is_integer(AcceptedMs), is_integer(NowMs)
->
    Dt = max(0, NowMs - AcceptedMs),
    case Dt >= Reset of
        true ->
            ok;
        false ->
            case {geohash:centre(PrevHash), geohash:centre(New)} of
                {{ok, From}, {ok, To}} ->
                    judge(
                        distance_m(From, To) - allowance(byte_size(PrevHash), byte_size(New)),
                        Dt,
                        Speed,
                        Reset
                    );
                _ ->
                    %% An unreadable cell fails open.
                    ok
            end
    end;
verdict(_Prev, _New, _NowMs, _Params) ->
    ok.

-spec judge(float(), non_neg_integer(), pos_integer(), pos_integer()) ->
    ok | {reject, pos_integer()}.
judge(Beyond, Dt, Speed, Reset) ->
    Excess = max(0.0, Beyond),
    case Excess * 1000 =< Speed * Dt of
        true ->
            ok;
        false ->
            Needed = ceil(Excess * 1000 / Speed) - Dt,
            {reject, max(1, min(Reset - Dt, Needed))}
    end.

-spec allowance(geohash:precision(), geohash:precision()) -> float().
allowance(P1, P2) ->
    (diagonal_m(P1) + diagonal_m(P2)) / 2.

%% Great-circle distance in metres between two {Lat, Lng} points in degrees (haversine).
-spec distance_m({number(), number()}, {number(), number()}) -> float().
distance_m({Lat1, Lng1}, {Lat2, Lng2}) ->
    Phi1 = rad(Lat1),
    Phi2 = rad(Lat2),
    DPhi = rad(Lat2 - Lat1),
    DLambda = rad(Lng2 - Lng1),
    SinP = math:sin(DPhi / 2),
    SinL = math:sin(DLambda / 2),
    H = SinP * SinP + math:cos(Phi1) * math:cos(Phi2) * SinL * SinL,
    %% Rounding can push H a hair past 1 for antipodal points.
    2 * ?R * math:asin(math:sqrt(min(1.0, max(0.0, H)))).

%% The diagonal of a cell of the given precision measured at the equator, where a degree of
%% longitude is longest: an upper bound that does not depend on the latitude. A geohash
%% character carries 5 bits, longitude first, so odd precisions have one more longitude bit.
-spec diagonal_m(geohash:precision()) -> float().
diagonal_m(Precision) when is_integer(Precision), Precision >= 1, Precision =< 12 ->
    Bits = 5 * Precision,
    LngBits = (Bits + 1) div 2,
    LatBits = Bits div 2,
    MetresPerDegree = ?R * math:pi() / 180,
    Width = 360 / (1 bsl LngBits) * MetresPerDegree,
    Height = 180 / (1 bsl LatBits) * MetresPerDegree,
    math:sqrt(Width * Width + Height * Height).

-spec rad(number()) -> float().
rad(Degrees) -> Degrees * math:pi() / 180.
