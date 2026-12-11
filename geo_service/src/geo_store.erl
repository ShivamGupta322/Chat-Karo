%% Persistence for rooms and profiles, and the seeded places; never coordinates. No function here
%% accepts a latitude or a longitude (places_in/2 takes a cell and stores nothing), so a raw coordinate can neither be stored nor reach a driver log line.
%% Rooms hold no location; ids are opaque (ADR-023): the document is the room name, the precision
%% and two timestamps. A profile holds only the XMPP localpart, the nickname, its state and
%% timestamps (ADR-017).
-module(geo_store).

-export([touch_room/2, touch_room/3, get_room/1]).
-export([idle_rooms/2, delete_room_if_idle/2, restore_room/1]).
-export([create_pending_profile/3, activate_profile/1, delete_profile/1, get_profile/1]).
-export([places_in/2]).
-export([add_report/4]).
-export_type([room/0, profile/0, place/0]).

-define(ROOMS, <<"rooms">>).
-define(PROFILES, <<"profiles">>).
-define(PLACES, <<"places">>).
-define(REPORTS, <<"reports">>).
%% Far more than a cell should hold; beyond it the choice of the most prominent is arbitrary.
-define(MAX_PLACES_READ, 200).
-define(DUPLICATE_KEY, 11000).
%% A pending reservation that is never activated is removed by the expiresAt_ttl index.
-define(PENDING_TTL_SECONDS, 600).

-type room() :: #{
    id := binary(),
    precision := geo_cell:precision(),
    created_at := erlang:timestamp(),
    last_active_at := erlang:timestamp()
}.

-type profile() :: #{
    id := binary(),
    nickname := binary(),
    state := pending | active,
    created_at := erlang:timestamp()
}.

-type place() :: #{name := binary(), kind := binary()}.

-spec touch_room(RoomId :: binary(), geo_cell:precision()) ->
    {ok, created | updated} | {error, mongo_unavailable | write_failed}.
touch_room(RoomId, Precision) ->
    touch_room(RoomId, Precision, os:timestamp()).

%% Upsert keyed by the room id. Two concurrent first touches can both try to insert; the loser
%% gets a duplicate-key error, and a single retry then takes the update path.
-spec touch_room(RoomId :: binary(), geo_cell:precision(), Now :: erlang:timestamp()) ->
    {ok, created | updated} | {error, mongo_unavailable | write_failed}.
touch_room(RoomId, Precision, Now) ->
    case upsert(RoomId, Precision, Now) of
        {error, {write_failed, ?DUPLICATE_KEY}} -> finish(upsert(RoomId, Precision, Now));
        Other -> finish(Other)
    end.

-spec upsert(binary(), geo_cell:precision(), erlang:timestamp()) ->
    {ok, geo_mongo:write_result()} | {error, geo_mongo:write_error()}.
upsert(RoomId, Precision, Now) ->
    Update = #{
        <<"$set">> => #{<<"lastActiveAt">> => Now},
        <<"$setOnInsert">> => #{
            <<"precision">> => Precision,
            <<"createdAt">> => Now
        }
    },
    geo_mongo:update_one(?ROOMS, #{<<"_id">> => RoomId}, Update, #{upsert => true}).

-spec finish({ok, geo_mongo:write_result()} | {error, geo_mongo:write_error()}) ->
    {ok, created | updated} | {error, mongo_unavailable | write_failed}.
finish({ok, #{upserted := true}}) -> {ok, created};
finish({ok, #{upserted := false}}) -> {ok, updated};
finish({error, mongo_unavailable}) -> {error, mongo_unavailable};
finish({error, {write_failed, _}}) -> {error, write_failed}.

-spec get_room(RoomId :: binary()) ->
    {ok, room()} | not_found | {error, mongo_unavailable | bad_document}.
get_room(RoomId) ->
    case geo_mongo:find_one(?ROOMS, #{<<"_id">> => RoomId}, #{}) of
        {ok, Doc} -> decode(Doc);
        not_found -> not_found;
        {error, mongo_unavailable} -> {error, mongo_unavailable}
    end.

%% Rooms last touched before Cutoff (the lastActiveAt index), at most Max; malformed documents are
%% left out (the TTL index removes them eventually). Used by geo_room_janitor (ADR-028).
-spec idle_rooms(Cutoff :: erlang:timestamp(), Max :: pos_integer()) ->
    {ok, [room()]} | {error, mongo_unavailable}.
idle_rooms(Cutoff, Max) ->
    Selector = #{<<"lastActiveAt">> => #{<<"$lt">> => Cutoff}},
    case geo_mongo:find(?ROOMS, Selector, #{}, Max) of
        {ok, Docs} -> {ok, [Room || D <- Docs, {ok, Room} <- [decode(D)]]};
        {error, mongo_unavailable} -> {error, mongo_unavailable}
    end.

%% Delete the room document only if nobody touched it since Cutoff (a locate in between keeps
%% it): the janitor's claim on the room.
-spec delete_room_if_idle(RoomId :: binary(), Cutoff :: erlang:timestamp()) ->
    ok | not_idle | {error, mongo_unavailable | write_failed}.
delete_room_if_idle(RoomId, Cutoff) ->
    Selector = #{<<"_id">> => RoomId, <<"lastActiveAt">> => #{<<"$lt">> => Cutoff}},
    case geo_mongo:delete_one(?ROOMS, Selector) of
        {ok, #{matched := 0}} -> not_idle;
        {ok, _} -> ok;
        {error, mongo_unavailable} -> {error, mongo_unavailable};
        {error, {write_failed, _}} -> {error, write_failed}
    end.

%% Put a claimed room's document back unchanged (its MUC room could not be deleted, so the janitor
%% retries it later). A document that exists again (a locate recreated it) is left alone.
-spec restore_room(room()) -> ok | {error, mongo_unavailable | write_failed}.
restore_room(#{
    id := Id, precision := Precision, created_at := CreatedAt, last_active_at := LastActiveAt
}) ->
    Doc = #{
        <<"_id">> => Id,
        <<"precision">> => Precision,
        <<"createdAt">> => CreatedAt,
        <<"lastActiveAt">> => LastActiveAt
    },
    case geo_mongo:insert_one(?ROOMS, Doc) of
        {ok, _} -> ok;
        {error, {write_failed, ?DUPLICATE_KEY}} -> ok;
        {error, mongo_unavailable} -> {error, mongo_unavailable};
        {error, {write_failed, _}} -> {error, write_failed}
    end.

-spec decode(map()) -> {ok, room()} | {error, bad_document}.
decode(#{
    <<"_id">> := Id,
    <<"precision">> := Precision,
    <<"createdAt">> := {_, _, _} = CreatedAt,
    <<"lastActiveAt">> := {_, _, _} = LastActiveAt
}) when
    Precision =:= 5; Precision =:= 6; Precision =:= 7
->
    case geo_room_name:is_room_id(Id) of
        true ->
            {ok, #{
                id => Id,
                precision => Precision,
                created_at => CreatedAt,
                last_active_at => LastActiveAt
            }};
        false ->
            {error, bad_document}
    end;
decode(_) ->
    {error, bad_document}.

%%% Places ---------------------------------------------------------------------------------

%% The seeded places (infra/mongo/seed-places.js) inside a cell, at most Max, the most prominent
%% (largest radiusM) first. Each has its precision-7 geohash, and cells nest, so "inside" is a
%% prefix: the range [Hash, Hash ~) on the geohash index. Malformed documents are left out.
-spec places_in(geohash:geohash(), Max :: pos_integer()) ->
    {ok, [place()]} | {error, mongo_unavailable}.
places_in(Hash, Max) ->
    Selector = #{
        <<"geohash">> => #{<<"$gte">> => Hash, <<"$lt">> => <<Hash/binary, "~">>}
    },
    Projector = #{<<"name">> => 1, <<"kind">> => 1, <<"radiusM">> => 1},
    case geo_mongo:find(?PLACES, Selector, Projector, ?MAX_PLACES_READ) of
        {ok, Docs} ->
            Sorted = lists:sort([
                {-Radius, Name, Kind}
             || #{<<"name">> := Name, <<"kind">> := Kind, <<"radiusM">> := Radius} <- Docs,
                is_binary(Name),
                is_binary(Kind),
                is_number(Radius)
            ]),
            {ok, [#{name => N, kind => K} || {_, N, K} <- lists:sublist(Sorted, Max)]};
        {error, mongo_unavailable} ->
            {error, mongo_unavailable}
    end.

%%% Reports --------------------------------------------------------------------------------

%% A message report (ADR-033), kept 30 days (the createdAt_ttl index). The reporter is not stored;
%% the same Id again is the same report.
-spec add_report(Id :: binary(), RoomId :: binary(), MessageId :: binary(), Reason :: binary()) ->
    ok | {error, mongo_unavailable | write_failed}.
add_report(Id, RoomId, MessageId, Reason) ->
    Doc = #{
        <<"_id">> => Id,
        <<"roomId">> => RoomId,
        <<"messageId">> => MessageId,
        <<"reason">> => Reason,
        <<"createdAt">> => os:timestamp()
    },
    case geo_mongo:insert_one(?REPORTS, Doc) of
        {ok, _} -> ok;
        {error, {write_failed, ?DUPLICATE_KEY}} -> ok;
        {error, mongo_unavailable} -> {error, mongo_unavailable};
        {error, {write_failed, _}} -> {error, write_failed}
    end.

%%% Profiles -------------------------------------------------------------------------------

%% The insert is the claim on the nickname: the case-insensitive unique index decides.
-spec create_pending_profile(binary(), binary(), erlang:timestamp()) ->
    ok | {error, nickname_taken | mongo_unavailable | write_failed}.
create_pending_profile(Localpart, Nickname, {Mega, Sec, Micro} = Now) ->
    Total = Mega * 1000000 + Sec + ?PENDING_TTL_SECONDS,
    Doc = #{
        <<"_id">> => Localpart,
        <<"nickname">> => Nickname,
        <<"state">> => <<"pending">>,
        <<"createdAt">> => Now,
        <<"expiresAt">> => {Total div 1000000, Total rem 1000000, Micro}
    },
    case geo_mongo:insert_one(?PROFILES, Doc) of
        {ok, _} ->
            ok;
        %% A duplicate key is the nickname index; an _id collision (random 128 bits) is
        %% negligible and would also read as taken.
        {error, {write_failed, ?DUPLICATE_KEY}} ->
            {error, nickname_taken};
        {error, mongo_unavailable} ->
            {error, mongo_unavailable};
        {error, {write_failed, _}} ->
            {error, write_failed}
    end.

-spec activate_profile(binary()) ->
    ok | {error, not_found | mongo_unavailable | write_failed}.
activate_profile(Localpart) ->
    Update = #{
        <<"$set">> => #{<<"state">> => <<"active">>},
        <<"$unset">> => #{<<"expiresAt">> => <<>>}
    },
    case geo_mongo:update_one(?PROFILES, #{<<"_id">> => Localpart}, Update, #{upsert => false}) of
        {ok, #{matched := 0}} -> {error, not_found};
        {ok, #{matched := _}} -> ok;
        {error, mongo_unavailable} -> {error, mongo_unavailable};
        {error, {write_failed, _}} -> {error, write_failed}
    end.

%% Deleting a profile that is already gone is fine.
-spec delete_profile(binary()) -> ok | {error, mongo_unavailable | write_failed}.
delete_profile(Localpart) ->
    case geo_mongo:delete_one(?PROFILES, #{<<"_id">> => Localpart}) of
        {ok, _} -> ok;
        {error, mongo_unavailable} -> {error, mongo_unavailable};
        {error, {write_failed, _}} -> {error, write_failed}
    end.

-spec get_profile(binary()) ->
    {ok, profile()} | not_found | {error, mongo_unavailable | bad_document}.
get_profile(Localpart) ->
    case geo_mongo:find_one(?PROFILES, #{<<"_id">> => Localpart}, #{}) of
        {ok, Doc} -> decode_profile(Doc);
        not_found -> not_found;
        {error, mongo_unavailable} -> {error, mongo_unavailable}
    end.

-spec decode_profile(map()) -> {ok, profile()} | {error, bad_document}.
decode_profile(#{
    <<"_id">> := Id,
    <<"nickname">> := Nickname,
    <<"state">> := State,
    <<"createdAt">> := {_, _, _} = CreatedAt
}) when
    is_binary(Id), is_binary(Nickname), (State =:= <<"pending">> orelse State =:= <<"active">>)
->
    {ok, #{
        id => Id,
        nickname => Nickname,
        state => state_atom(State),
        created_at => CreatedAt
    }};
decode_profile(_) ->
    {error, bad_document}.

-spec state_atom(binary()) -> pending | active.
state_atom(<<"pending">>) -> pending;
state_atom(<<"active">>) -> active.
