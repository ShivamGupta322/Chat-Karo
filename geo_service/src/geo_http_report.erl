%% POST /api/report (ADR-033): report a message of a room to the operator. Answers 204, also for a
%% repeat of the same report. The body holds no text of the message and no nickname: the operator
%% finds the message in the room's archive by its id.
%%
%% Who reported is not stored: a reporter next to a room and a time would be a location history.
%% The document's _id is an HMAC of reporter, room and message, so a repeat is recognised.
%%
%% Order: method 405, token 401, query 400, the user's token bucket 429, body 415/413/400, room
%% unknown 404. Nothing about a report is logged.
-module(geo_http_report).
-behaviour(cowboy_handler).

-export([init/2]).
-export_type([cfg/0]).

-define(MAX_BODY, 512).
-define(MAX_MESSAGE_ID, 128).
-define(REASONS, [<<"spam">>, <<"harassment">>, <<"inappropriate">>, <<"other">>]).

-type cfg() :: #{jwt_secret := binary(), xmpp_domain := binary(), muc_domain := binary()}.
-type report() :: #{room := binary(), message := binary(), reason := binary()}.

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
query_check(Sub, Req, #{xmpp_domain := Domain} = Cfg) ->
    case cowboy_req:qs(Req) of
        <<>> ->
            case geo_rate:take_user(report, <<Sub/binary, "@", Domain/binary>>) of
                ok -> read(Sub, Req, Cfg);
                {limited, Seconds} -> geo_http_reply:rate_limited(Seconds, Req)
            end;
        _ ->
            geo_http_reply:error_reply(
                400, <<"invalid_request">>, <<"Query parameters are not accepted.">>, Req
            )
    end.

-spec read(binary(), cowboy_req:req(), cfg()) -> cowboy_req:req().
read(Sub, Req0, #{muc_domain := MucDomain} = Cfg) ->
    case geo_http_json:read_json_object(Req0, ?MAX_BODY) of
        {ok, Body, Req} ->
            case parse(Body, MucDomain) of
                {ok, Report} ->
                    check_room(Sub, Report, Req, Cfg);
                {error, invalid_report} ->
                    geo_http_reply:error_reply(
                        400,
                        <<"invalid_request">>,
                        <<"Send {\"room_jid\", \"message_id\", \"reason\"}.">>,
                        Req
                    )
            end;
        {error, Status, Code, Message, Req} ->
            geo_http_reply:error_reply(Status, Code, Message, Req)
    end.

-spec parse(map(), binary()) -> {ok, report()} | {error, invalid_report}.
parse(
    #{<<"room_jid">> := RoomJid, <<"message_id">> := MessageId, <<"reason">> := Reason} = Body,
    MucDomain
) when map_size(Body) =:= 3, is_binary(MessageId) ->
    Valid =
        geo_room_name:is_room_jid(RoomJid, MucDomain) andalso
            byte_size(MessageId) >= 1 andalso byte_size(MessageId) =< ?MAX_MESSAGE_ID andalso
            lists:all(fun(C) -> C > $\s andalso C < 127 end, binary_to_list(MessageId)) andalso
            lists:member(Reason, ?REASONS),
    case Valid of
        true ->
            [RoomId, _] = binary:split(RoomJid, <<"@">>),
            {ok, #{room => RoomId, message => MessageId, reason => Reason}};
        false ->
            {error, invalid_report}
    end;
parse(_, _) ->
    {error, invalid_report}.

-spec check_room(binary(), report(), cowboy_req:req(), cfg()) -> cowboy_req:req().
check_room(Sub, #{room := RoomId} = Report, Req, #{jwt_secret := Key}) ->
    case geo_store:get_room(RoomId) of
        {error, mongo_unavailable} ->
            unavailable(Req);
        {ok, _} ->
            save(report_id(Key, Sub, Report), Report, Req);
        _ ->
            geo_http_reply:error_reply(404, <<"not_found">>, <<"No such room.">>, Req)
    end.

%% The parts cannot run into each other: none of them can contain a NUL.
-spec report_id(binary(), binary(), report()) -> binary().
report_id(Key, Sub, #{room := RoomId, message := MessageId}) ->
    Data = [<<"nearby-report/v1", 0>>, Sub, 0, RoomId, 0, MessageId],
    binary:encode_hex(binary:part(crypto:mac(hmac, sha256, Key, Data), 0, 16), lowercase).

-spec save(binary(), report(), cowboy_req:req()) -> cowboy_req:req().
save(Id, #{room := RoomId, message := MessageId, reason := Reason}, Req) ->
    case geo_store:add_report(Id, RoomId, MessageId, Reason) of
        ok -> cowboy_req:reply(204, #{<<"cache-control">> => <<"no-store">>}, Req);
        {error, _} -> unavailable(Req)
    end.

-spec unavailable(cowboy_req:req()) -> cowboy_req:req().
unavailable(Req0) ->
    Req = cowboy_req:set_resp_header(<<"retry-after">>, <<"5">>, Req0),
    geo_http_reply:error_reply(
        503, <<"service_unavailable">>, <<"Try again in a few seconds.">>, Req
    ).
