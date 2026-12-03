%% Pure cell model (ADR-001): range level -> geohash precision and cells. Room names are
%% geo_room_name's job (ADR-023); a cell is never turned into a stored location.
%% No logging, no processes. Errors are atoms only and never echo the input, because the
%% inputs of from_point/3 are raw coordinates.
-module(geo_cell).

-export([
    precision/1,
    parse_range/1,
    from_point/3,
    parse_cell/2
]).
-export_type([range/0, precision/0, cell/0]).

-type range() :: block | neighbourhood | area.
-type precision() :: 5 | 6 | 7.
-type cell() :: #{precision := precision(), geohash := geohash:geohash()}.

-spec precision(range()) -> precision().
precision(block) -> 7;
precision(neighbourhood) -> 6;
precision(area) -> 5.

-spec parse_range(term()) -> {ok, range()} | {error, invalid_range}.
parse_range(<<"block">>) -> {ok, block};
parse_range(<<"neighbourhood">>) -> {ok, neighbourhood};
parse_range(<<"area">>) -> {ok, area};
parse_range(_) -> {error, invalid_range}.

%% The coordinates are used to compute the cell and then dropped.
-spec from_point(Lat :: term(), Lng :: term(), range()) ->
    {ok, cell()} | {error, lat_out_of_range | lng_out_of_range}.
from_point(Lat, Lng, Range) ->
    Precision = precision(Range),
    case geohash:encode(Lat, Lng, Precision) of
        {ok, Hash} -> {ok, #{precision => Precision, geohash => Hash}};
        {error, lat_out_of_range} -> {error, lat_out_of_range};
        {error, lng_out_of_range} -> {error, lng_out_of_range}
    end.

-spec parse_cell(term(), term()) -> {ok, cell()} | {error, invalid_cell}.
parse_cell(Precision, Hash) when
    (Precision =:= 5 orelse Precision =:= 6 orelse Precision =:= 7),
    is_binary(Hash),
    byte_size(Hash) =:= Precision
->
    case geohash:bounds(Hash) of
        {ok, _} -> {ok, #{precision => Precision, geohash => Hash}};
        {error, invalid_geohash} -> {error, invalid_cell}
    end;
parse_cell(_, _) ->
    {error, invalid_cell}.
