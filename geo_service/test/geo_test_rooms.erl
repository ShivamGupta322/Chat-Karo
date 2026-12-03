%% Opaque room names for the CT suites (ADR-023): the test key of the plan vectors, which differs from every
%% suite's JWT secret. Only the suites use it; production code gets the key from geo_config.
-module(geo_test_rooms).

-export([key/0, key_string/0, id/1, jid/1, jid/2, domain/0]).

-define(KEY, "test-room-name-key-0123456789abcdef").
-define(DOMAIN, <<"muc.chaterl.localhost">>).

-spec key() -> binary().
key() -> <<?KEY>>.

%% For application:set_env(geo_service, room_name_secret, ...).
-spec key_string() -> string().
key_string() -> ?KEY.

-spec domain() -> binary().
domain() -> ?DOMAIN.

%% Room id of the geohash cell (precision = its length).
-spec id(binary()) -> binary().
id(Hash) ->
    geo_room_name:room_id(key(), #{precision => byte_size(Hash), geohash => Hash}).

-spec jid(binary()) -> binary().
jid(Hash) -> jid(Hash, ?DOMAIN).

-spec jid(binary(), binary()) -> binary().
jid(Hash, MucDomain) ->
    geo_room_name:room_jid(key(), #{precision => byte_size(Hash), geohash => Hash}, MucDomain).
