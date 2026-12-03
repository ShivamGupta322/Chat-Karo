%% Opaque cell room names (ADR-023). Pure: no logging, no processes.
%%
%% A cell room is named "r_" + 26 lowercase base32 characters (RFC 4648 alphabet, lowercased:
%% a-z and 2-7, which survives MongooseIM's nodeprep case folding): the first 130 bits of
%% HMAC-SHA256(Key, "nearby-room/v1:" ++ Precision ++ ":" ++ Geohash). 130 bits is exactly 26
%% characters, no padding. The tag and the precision give domain separation.
%%
%% The key is the whole secret: with it every cell's name can be recomputed offline. Without it
%% a name reveals nothing about its cell. Nothing in geo_service parses a name back into a cell;
%% the guards are format checks only. Never log a name together with a cell or a subject.
-module(geo_room_name).

-export([room_id/2, room_jid/3, is_room_id/1, is_room_jid/2]).

-define(PREFIX, <<"r_">>).
-define(TAG, <<"nearby-room/v1:">>).
-define(BITS, 130).
-define(ALPHABET, <<"abcdefghijklmnopqrstuvwxyz234567">>).

-spec room_id(Key :: binary(), geo_cell:cell()) -> <<_:224>>.
room_id(Key, #{precision := Precision, geohash := Hash}) ->
    Data = <<?TAG/binary, ($0 + Precision), ":", Hash/binary>>,
    <<Bits:?BITS/bitstring, _/bitstring>> = crypto:mac(hmac, sha256, Key, Data),
    Chars = <<<<(char(V))>> || <<V:5>> <= Bits>>,
    <<?PREFIX/binary, Chars/binary>>.

-spec room_jid(Key :: binary(), geo_cell:cell(), MucDomain :: binary()) -> binary().
room_jid(Key, Cell, MucDomain) ->
    <<(room_id(Key, Cell))/binary, "@", MucDomain/binary>>.

%% Exactly "r_" and 26 characters of [a-z2-7]. Total on any term.
-spec is_room_id(term()) -> boolean().
is_room_id(<<"r_", Chars:26/binary>>) ->
    lists:all(fun is_b32/1, binary_to_list(Chars));
is_room_id(_) ->
    false.

%% <room id>@MucDomain, nothing else (no resource, no second "@").
-spec is_room_jid(term(), MucDomain :: binary()) -> boolean().
is_room_jid(RoomJid, MucDomain) when is_binary(RoomJid) ->
    case binary:split(RoomJid, <<"@">>) of
        [Local, MucDomain] -> is_room_id(Local);
        _ -> false
    end;
is_room_jid(_, _) ->
    false.

-spec char(0..31) -> byte().
char(V) -> binary:at(?ALPHABET, V).

-spec is_b32(byte()) -> boolean().
is_b32(C) -> (C >= $a andalso C =< $z) orelse (C >= $2 andalso C =< $7).
