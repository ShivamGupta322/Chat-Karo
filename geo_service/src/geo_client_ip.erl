%% Pure client-IP resolution for the per-IP rate limits (ADR-026). No logging, no processes;
%% every function is total for any input (the peer and the X-Forwarded-For header are
%% attacker-controlled bytes) and no function echoes its input in an error.
%%
%% The client is the TCP peer, unless the peer is a trusted proxy: then X-Forwarded-For is
%% walked from the right (the hop the proxy appended is the most trustworthy one), skipping
%% trusted proxies, and the first untrusted hop is the client. Entries to the left of it are
%% client-supplied and never consulted. An entry that does not parse stops the walk at the last
%% trusted hop seen, so garbage can never move the bucket to an address of the attacker's choice.
%%
%% Bucket keys are the address truncated to what one subscriber controls: the whole IPv4
%% address, the /64 of an IPv6 address. IPv4-mapped IPv6 addresses are IPv4.
-module(geo_client_ip).

-export([resolve/3, bucket_key/1, parse_cidrs/1, in_any/2]).
-export_type([cidr/0]).

-define(MAX_HOPS, 32).
-define(MAX_CIDRS, 32).
-define(MAX_ENTRY, 64).

-type cidr() :: {inet:ip_address(), 0..128}.

%% Peer is what cowboy_req:peer/1 returns: {Ip, Port}.
-spec resolve(Peer :: term(), Xff :: binary() | undefined, [cidr()]) ->
    inet:ip_address() | unknown.
resolve(Peer, Xff, Trusted) ->
    case peer_ip(Peer) of
        unknown ->
            unknown;
        PeerIp ->
            case Trusted =/= [] andalso is_binary(Xff) andalso in_any(PeerIp, Trusted) of
                true -> walk(hops(Xff), Trusted, PeerIp, PeerIp);
                false -> PeerIp
            end
    end.

%% Rightmost first. Last is the last trusted hop seen; Examined the entry walked most recently
%% (the left-most one when every hop was trusted).
-spec walk([binary()], [cidr()], inet:ip_address(), inet:ip_address()) -> inet:ip_address().
walk([], _Trusted, _LastTrusted, Examined) ->
    Examined;
walk([Entry | Rest], Trusted, LastTrusted, _Examined) ->
    case parse_ip(Entry) of
        error ->
            LastTrusted;
        {ok, Ip} ->
            case in_any(Ip, Trusted) of
                true -> walk(Rest, Trusted, Ip, Ip);
                false -> Ip
            end
    end.

%% At most ?MAX_HOPS entries from the right, rightmost first, whitespace trimmed.
-spec hops(binary()) -> [binary()].
hops(Xff) ->
    Entries = lists:reverse(binary:split(Xff, <<",">>, [global])),
    [trim(E) || E <- lists:sublist(Entries, ?MAX_HOPS)].

-spec trim(binary()) -> binary().
trim(Bin) ->
    string:trim(Bin, both, " \t").

%% No ports and no brackets (inet:parse_strict_address/1 refuses them), no zone ids (parse_ip_raw/1).
-spec parse_ip(binary()) -> {ok, inet:ip_address()} | error.
parse_ip(Bin) when byte_size(Bin) >= 2, byte_size(Bin) =< ?MAX_ENTRY ->
    case parse_ip_raw(Bin) of
        {ok, Ip} -> {ok, normalise(Ip)};
        error -> error
    end;
parse_ip(_) ->
    error.

-spec peer_ip(term()) -> inet:ip_address() | unknown.
peer_ip({Ip, Port}) when is_integer(Port) ->
    case valid_ip(Ip) of
        true -> normalise(Ip);
        false -> unknown
    end;
peer_ip(_) ->
    unknown.

-spec valid_ip(term()) -> boolean().
valid_ip({A, B, C, D}) ->
    lists:all(fun(X) -> is_integer(X) andalso X >= 0 andalso X =< 255 end, [A, B, C, D]);
valid_ip({A, B, C, D, E, F, G, H}) ->
    lists:all(fun(X) -> is_integer(X) andalso X >= 0 andalso X =< 65535 end, [
        A, B, C, D, E, F, G, H
    ]);
valid_ip(_) ->
    false.

%% ::ffff:a.b.c.d is the IPv4 address a.b.c.d.
-spec normalise(inet:ip_address()) -> inet:ip_address().
normalise({0, 0, 0, 0, 0, 16#ffff, Hi, Lo}) ->
    {Hi bsr 8, Hi band 255, Lo bsr 8, Lo band 255};
normalise(Ip) ->
    Ip.

%% <<4, A, B, C, D>> for IPv4, <<6, First64Bits:64>> for IPv6.
-spec bucket_key(inet:ip_address() | unknown) -> binary().
bucket_key({A, B, C, D} = Ip) when is_tuple(Ip) ->
    case valid_ip(Ip) of
        true -> <<4, A, B, C, D>>;
        false -> <<"unknown">>
    end;
bucket_key({A, B, C, D, _, _, _, _} = Ip) ->
    case valid_ip(Ip) of
        true ->
            case normalise(Ip) of
                {_, _, _, _} = V4 -> bucket_key(V4);
                _ -> <<6, A:16, B:16, C:16, D:16>>
            end;
        false ->
            <<"unknown">>
    end;
bucket_key(_) ->
    <<"unknown">>.

%% Comma-separated IPs and CIDRs (string or binary); "" is the empty list. A bare address is a
%% host route. Host bits are masked; prefix 0, a prefix beyond the family, junk, an empty entry
%% and more than ?MAX_CIDRS entries are all `error`.
-spec parse_cidrs(term()) -> {ok, [cidr()]} | error.
parse_cidrs(Value) ->
    case text(Value) of
        {ok, Bin} ->
            case trim(Bin) of
                <<>> ->
                    {ok, []};
                Trimmed ->
                    Entries = binary:split(Trimmed, <<",">>, [global]),
                    case length(Entries) =< ?MAX_CIDRS of
                        true -> parse_entries(Entries, []);
                        false -> error
                    end
            end;
        error ->
            error
    end.

-spec parse_entries([binary()], [cidr()]) -> {ok, [cidr()]} | error.
parse_entries([], Acc) ->
    {ok, lists:reverse(Acc)};
parse_entries([Entry | Rest], Acc) ->
    case parse_cidr(trim(Entry)) of
        {ok, Cidr} -> parse_entries(Rest, [Cidr | Acc]);
        error -> error
    end.

-spec parse_cidr(binary()) -> {ok, cidr()} | error.
parse_cidr(Entry) when byte_size(Entry) >= 2, byte_size(Entry) =< ?MAX_ENTRY ->
    case binary:split(Entry, <<"/">>) of
        [AddrBin] -> cidr(parse_ip_raw(AddrBin), host_prefix);
        [AddrBin, LenBin] -> cidr(parse_ip_raw(AddrBin), parse_len(LenBin));
        _ -> error
    end;
parse_cidr(_) ->
    error.

%% Not normalised: an operator who writes an IPv6 range means an IPv6 range.
-spec parse_ip_raw(binary()) -> {ok, inet:ip_address()} | error.
parse_ip_raw(Bin) ->
    %% inet accepts an IPv6 zone id ("fe80::1%eth0"): not an address a proxy would send.
    case binary:match(Bin, <<"%">>) of
        nomatch ->
            case inet:parse_strict_address(binary_to_list(Bin)) of
                {ok, Ip} -> {ok, Ip};
                {error, _} -> error
            end;
        _ ->
            error
    end.

-spec parse_len(binary()) -> {ok, non_neg_integer()} | error.
parse_len(Bin) when byte_size(Bin) >= 1, byte_size(Bin) =< 3 ->
    case lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(Bin)) of
        true -> {ok, binary_to_integer(Bin)};
        false -> error
    end;
parse_len(_) ->
    error.

-spec cidr({ok, inet:ip_address()} | error, host_prefix | {ok, non_neg_integer()} | error) ->
    {ok, cidr()} | error.
cidr({ok, Ip}, host_prefix) ->
    {ok, {Ip, family_bits(Ip)}};
cidr({ok, Ip}, {ok, Len}) when Len >= 1 ->
    case Len =< family_bits(Ip) of
        true -> {ok, {mask(Ip, Len), Len}};
        false -> error
    end;
cidr(_, _) ->
    error.

-spec family_bits(inet:ip_address()) -> 32 | 128.
family_bits({_, _, _, _}) -> 32;
family_bits({_, _, _, _, _, _, _, _}) -> 128.

-spec mask(inet:ip_address(), pos_integer()) -> inet:ip_address().
mask(Ip, Len) ->
    Bits = family_bits(Ip),
    Int = to_int(Ip),
    Keep = ((1 bsl Len) - 1) bsl (Bits - Len),
    from_int(Int band Keep, Bits).

-spec to_int(inet:ip_address()) -> non_neg_integer().
to_int({A, B, C, D}) ->
    <<N:32>> = <<A, B, C, D>>,
    N;
to_int({A, B, C, D, E, F, G, H}) ->
    <<N:128>> = <<A:16, B:16, C:16, D:16, E:16, F:16, G:16, H:16>>,
    N.

-spec from_int(non_neg_integer(), 32 | 128) -> inet:ip_address().
from_int(N, 32) ->
    <<A, B, C, D>> = <<N:32>>,
    {A, B, C, D};
from_int(N, 128) ->
    <<A:16, B:16, C:16, D:16, E:16, F:16, G:16, H:16>> = <<N:128>>,
    {A, B, C, D, E, F, G, H}.

%% False for an address of another family than the CIDR (no crash, no coercion).
-spec in_any(inet:ip_address(), [cidr()]) -> boolean().
in_any(Ip, Cidrs) ->
    lists:any(fun(Cidr) -> in_cidr(Ip, Cidr) end, Cidrs).

-spec in_cidr(inet:ip_address(), cidr()) -> boolean().
in_cidr(Ip, {Net, Len}) ->
    case valid_ip(Ip) andalso family_bits(Ip) =:= family_bits(Net) of
        true -> mask(Ip, Len) =:= Net;
        false -> false
    end.

-spec text(term()) -> {ok, binary()} | error.
text(Bin) when is_binary(Bin) ->
    {ok, Bin};
text(List) when is_list(List) ->
    case lists:all(fun(C) -> is_integer(C) andalso C >= 0 andalso C =< 255 end, List) of
        true -> {ok, list_to_binary(List)};
        false -> error
    end;
text(_) ->
    error.
