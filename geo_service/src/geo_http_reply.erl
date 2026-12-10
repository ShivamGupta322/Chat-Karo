-module(geo_http_reply).

-export([json/3, json_ordered/3, error_reply/4, unauthorized/2, rate_limited/2, implausible_move/2]).

-spec json(cowboy:http_status(), map(), cowboy_req:req()) -> cowboy_req:req().
json(Status, Body, Req) ->
    cowboy_req:reply(Status, headers(), json:encode(Body), Req).

%% Same as json/3 but keeps the key order of the list (map encoding sorts the keys).
-spec json_ordered(cowboy:http_status(), [{binary(), binary() | integer()}], cowboy_req:req()) ->
    cowboy_req:req().
json_ordered(Status, Pairs, Req) ->
    Body = json:encode_key_value_list(Pairs, fun json:encode_value/2),
    cowboy_req:reply(Status, headers(), Body, Req).

-spec error_reply(cowboy:http_status(), binary(), binary(), cowboy_req:req()) -> cowboy_req:req().
error_reply(Status, Code, Message, Req) ->
    json(Status, #{<<"error">> => Code, <<"message">> => Message}, Req).

-spec unauthorized(missing | invalid, cowboy_req:req()) -> cowboy_req:req().
unauthorized(Why, Req0) ->
    Req = cowboy_req:set_resp_header(
        <<"www-authenticate">>, geo_http_auth:www_authenticate(Why), Req0
    ),
    error_reply(401, <<"unauthorized">>, <<"A valid bearer token is required.">>, Req).

%% 429: a token bucket is empty (ADR-026). Seconds is the retry-after value.
-spec rate_limited(pos_integer(), cowboy_req:req()) -> cowboy_req:req().
rate_limited(Seconds, Req0) ->
    Req = cowboy_req:set_resp_header(<<"retry-after">>, integer_to_binary(Seconds), Req0),
    error_reply(429, <<"rate_limited">>, <<"Too many requests. Try again later.">>, Req).

%% 409, not 429: not a rate problem, and the client must tell the two apart.
-spec implausible_move(pos_integer(), cowboy_req:req()) -> cowboy_req:req().
implausible_move(Seconds, Req0) ->
    Req = cowboy_req:set_resp_header(<<"retry-after">>, integer_to_binary(Seconds), Req0),
    error_reply(
        409,
        <<"implausible_move">>,
        <<"This location is too far from your last one. Try again later.">>,
        Req
    ).

-spec headers() -> cowboy:http_headers().
headers() ->
    #{
        <<"content-type">> => <<"application/json">>,
        <<"cache-control">> => <<"no-store">>,
        <<"x-content-type-options">> => <<"nosniff">>
    }.
