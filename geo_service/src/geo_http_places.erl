%% POST /api/places (ADR-031): the named places inside a cell, most prominent first. Places are
%% public, seeded data; the answer holds names and kinds only.
%%
%% POST with a body, not GET with ?cell=: a URL ends up in access logs and browser history, and a
%% cell next to a client address is a location.
%%
%% Order: method 405, token 401, query 400, the user's token bucket 429, body 415/413/400. The
%% cell is never logged.
-module(geo_http_places).
-behaviour(cowboy_handler).

-export([init/2]).
-export_type([cfg/0]).

-define(MAX_BODY, 64).
-define(MAX_PLACES, 5).

-type cfg() :: #{jwt_secret := binary(), xmpp_domain := binary()}.

-spec init(cowboy_req:req(), cfg()) -> {ok, cowboy_req:req(), cfg()}.
init(Req0, Cfg) ->
    Req =
        case cowboy_req:method(Req0) of
            <<"POST">> ->
                authenticate(Req0, Cfg);
            _ ->
                Req1 = cowboy_req:set_resp_header(<<"allow">>, <<"POST">>, Req0),
                geo_http_reply:error_reply(
                    405, <<"method_not_allowed">>, <<"Use POST on this path.">>, Req1
                )
        end,
    {ok, Req, Cfg}.

-spec authenticate(cowboy_req:req(), cfg()) -> cowboy_req:req().
authenticate(Req, #{jwt_secret := Key} = Cfg) ->
    Header = cowboy_req:header(<<"authorization">>, Req, undefined),
    case geo_http_auth:check_user(Header, Key, erlang:system_time(second)) of
        {ok, Sub} -> query_check(Sub, Req, Cfg);
        {error, Why} -> geo_http_reply:unauthorized(Why, Req)
    end.

-spec query_check(binary(), cowboy_req:req(), cfg()) -> cowboy_req:req().
query_check(Sub, Req, #{xmpp_domain := Domain}) ->
    case cowboy_req:qs(Req) of
        <<>> ->
            case geo_rate:take_user(places, <<Sub/binary, "@", Domain/binary>>) of
                ok -> read(Req);
                {limited, Seconds} -> geo_http_reply:rate_limited(Seconds, Req)
            end;
        _ ->
            geo_http_reply:error_reply(
                400, <<"invalid_request">>, <<"Query parameters are not accepted.">>, Req
            )
    end.

-spec read(cowboy_req:req()) -> cowboy_req:req().
read(Req0) ->
    case geo_http_json:read_json_object(Req0, ?MAX_BODY) of
        {ok, Body, Req} ->
            case cell(Body) of
                {ok, Cell} ->
                    places(Cell, Req);
                {error, invalid_cell} ->
                    geo_http_reply:error_reply(
                        400,
                        <<"invalid_request">>,
                        <<"Send {\"cell\": a geohash of 5 to 7 characters}.">>,
                        Req
                    )
            end;
        {error, Status, Code, Message, Req} ->
            geo_http_reply:error_reply(Status, Code, Message, Req)
    end.

-spec cell(map()) -> {ok, geo_cell:cell()} | {error, invalid_cell}.
cell(#{<<"cell">> := Hash} = Body) when map_size(Body) =:= 1, is_binary(Hash) ->
    geo_cell:parse_cell(byte_size(Hash), Hash);
cell(_) ->
    {error, invalid_cell}.

-spec places(geo_cell:cell(), cowboy_req:req()) -> cowboy_req:req().
places(#{geohash := Hash}, Req0) ->
    case geo_store:places_in(Hash, ?MAX_PLACES) of
        {ok, Places} ->
            geo_http_reply:json(
                200,
                #{
                    <<"cell">> => Hash,
                    <<"places">> => [
                        #{<<"name">> => Name, <<"kind">> => Kind}
                     || #{name := Name, kind := Kind} <- Places
                    ]
                },
                Req0
            );
        {error, mongo_unavailable} ->
            Req = cowboy_req:set_resp_header(<<"retry-after">>, <<"5">>, Req0),
            geo_http_reply:error_reply(
                503, <<"service_unavailable">>, <<"Try again in a few seconds.">>, Req
            )
    end.
