%% A fake MongooseIM admin GraphQL endpoint for geo_session_SUITE. It answers
%% POST /api/graphql in the shapes the supervisor probed live on MongooseIM 6.2.1 and records
%% each request (operation, Authorization header, decoded variables) in an ETS table that a
%% keeper process owns, so the table outlives the Common Test process that created it.
%%
%% Modes (set per test case):
%%   ok            register and remove succeed
%%   exists        register answers "exists", remove succeeds
%%   full          register answers "limit_per_domain_exceeded" (auth.max_users_per_domain)
%%   unauthorized  every request is 401 wrong_credentials
%%   http503       every request is 503
%%   slow          register answers ok after 7 s (longer than the client timeout)
%%   garbage       every request is 200 with a non-JSON body
%%   slow_check    checkPassword answers after 7 s (everything else as ok)
%%   room_unloaded the MUC operations behave like a MongooseIM whose rooms are not loaded (same
%%                 as ok; the default). Rooms live in ETS: set_member answers room_not_found
%%                 until a create (which needs a registered owner) loaded the room.
%%   owner_missing createInstantRoom always answers user_not_found
%%   configure_mismatch changeRoomConfiguration echoes publicList flipped
%%   slow_room     every MUC operation answers after 7 s
%%   none_503      setUserAffiliation with NONE (revoke) answers 503; everything else as ok
%%   slow_member   setUserAffiliation with MEMBER answers after 1 s
%%   {slow_for, UserJid} every MUC operation naming that user (set_member, set_none, exit)
%%                 answers after 7 s; other users are served normally
%%   list_503      listRooms / listRoomAffiliations / listRoomUsers answer 503 (reads fail, the
%%                 rest as ok)
%%   users_garbage listRoomUsers answers 200 with a non-JSON body (the rest as ok)
%%   delete_503    deleteRoom answers 503 (the rest as ok)
%% deleteRoom (ADR-028) destroys a loaded room with its affiliations and occupants, like the real
%% server; an unloaded room answers room_not_found. is_loaded/1 tells whether a room is loaded.
%% Read operations (ADR-022, like the real server they see loaded rooms only): listRooms lists
%% the loaded rooms (whatever `from` is); listRoomAffiliations answers the owner nearby-rooms@<domain>
%% as OWNER plus every {aff, Room, User} as MEMBER, or room_not_found when the room is not loaded;
%% listRoomUsers answers the {occupant, Room, FullJid} rows or room_not_found. put_aff/2,
%% load_room/1 and set_occupant/2 prepare that state. set_none also removes that user's
%% occupant rows of the room (the 321 kick); reset/0 also clears the occupants.
%% Affiliations are kept in ETS ({aff, Room, User}); set_member adds, set_none removes (room
%% loaded) or answers room_not_found (not loaded). reset/0 unloads the rooms but keeps the
%% affiliations, like a MongooseIM restart (persistent rooms keep their affiliations in the
%% database). affs/1 lists a user's rooms.
%% A successful register (modes ok, exists never registers) stores {{pw, Jid}, Password} so
%% that checkPassword can answer: equal -> correct true, different -> correct false, no entry ->
%% 200 user_does_not_exist whose message echoes the password (the shape probed live, which is
%% why nothing may log an admin body). forget_user/1 deletes the entry.
-module(geo_fake_mim).
-behaviour(cowboy_handler).

-export([start/0, stop/0, port/0, stop_listener/0, start_listener/1]).
-export([set_mode/1, reset/0, reset_calls/0, calls/0, forget_user/1, affs/1, account_count/0]).
-export([put_aff/2, load_room/1, set_occupant/2, del_occupant/2, occupants/1, clear_state/0]).
-export([is_loaded/1]).

-export([put_secret/1, secrets/0, log_event/1, log_events/0]).
-export([init/2]).

-define(TABLE, geo_fake_mim_tab).
-define(LISTENER, geo_fake_mim_listener).
-define(SLOW_MS, 7000).

-spec start() -> {ok, inet:port_number()}.
start() ->
    Parent = self(),
    Keeper = spawn(fun() ->
        ?TABLE = ets:new(?TABLE, [named_table, public, ordered_set]),
        true = ets:insert(?TABLE, {mode, ok}),
        Parent ! {keeper_ready, self()},
        receive
            stop -> ok
        end
    end),
    receive
        {keeper_ready, Keeper} -> ok
    after 5000 -> error(keeper_timeout)
    end,
    true = register(geo_fake_mim_keeper, Keeper),
    start_listener(0).

-spec stop() -> ok.
stop() ->
    stop_listener(),
    case whereis(geo_fake_mim_keeper) of
        undefined ->
            ok;
        Keeper ->
            Keeper ! stop,
            ok
    end.

-spec start_listener(inet:port_number()) -> {ok, inet:port_number()}.
start_listener(Port) ->
    {ok, _} = application:ensure_all_started(cowboy),
    Dispatch = cowboy_router:compile([{'_', [{"/api/graphql", ?MODULE, []}]}]),
    {ok, _} = cowboy:start_clear(
        ?LISTENER, [{ip, {127, 0, 0, 1}}, {port, Port}], #{env => #{dispatch => Dispatch}}
    ),
    {ok, ranch:get_port(?LISTENER)}.

-spec stop_listener() -> ok.
stop_listener() ->
    _ = cowboy:stop_listener(?LISTENER),
    ok.

-spec port() -> inet:port_number().
port() -> ranch:get_port(?LISTENER).

-type mode() ::
    ok
    | exists
    | full
    | unauthorized
    | http503
    | slow
    | slow_check
    | garbage
    | room_unloaded
    | owner_missing
    | configure_mismatch
    | slow_room
    | none_503
    | slow_member
    | list_503
    | users_garbage
    | {slow_for, UserJid :: binary()}.
-type op() ::
    register
    | remove
    | check
    | set_member
    | set_none
    | create
    | configure
    | exit
    | list_rooms
    | list_affs
    | list_users
    | other.

-spec set_mode(mode()) -> ok.
set_mode(Mode) ->
    true = ets:insert(?TABLE, {mode, Mode}),
    ok.

%% Forget the recorded requests only.
-spec reset_calls() -> ok.
reset_calls() ->
    ets:match_delete(?TABLE, {{call, '_'}, '_'}),
    ok.

%% Forget the recorded requests and unload every room (not the affiliations, secrets, log
%% events or accounts).
-spec reset() -> ok.
reset() ->
    ets:match_delete(?TABLE, {{call, '_'}, '_'}),
    ets:match_delete(?TABLE, {{room, '_'}, '_'}),
    ets:match_delete(?TABLE, {{occupant, '_', '_'}, '_'}),
    ok.

-spec calls() -> [#{op := op(), auth := term(), vars := map()}].

calls() ->
    [Call || {{call, _}, Call} <- ets:tab2list(?TABLE)].

%% The rooms (sorted) in which the user holds an affiliation.
-spec affs(UserJid :: binary()) -> [binary()].
affs(User) ->
    lists:sort([Room || {{aff, Room, U}, _} <- ets:tab2list(?TABLE), U =:= User]).

%% The user holds the MEMBER affiliation in the room (the room need not be loaded).
-spec put_aff(Room :: binary(), UserJid :: binary()) -> ok.
put_aff(Room, User) ->
    true = ets:insert(?TABLE, {{aff, Room, User}, member}),
    ok.

-spec load_room(Room :: binary()) -> ok.
load_room(Room) ->
    true = ets:insert(?TABLE, {{room, Room}, loaded}),
    ok.

%% The full JID is an occupant of the room.
-spec set_occupant(Room :: binary(), FullJid :: binary()) -> ok.
set_occupant(Room, FullJid) ->
    true = ets:insert(?TABLE, {{occupant, Room, FullJid}, true}),
    ok.

%% The full JID is no longer an occupant of the room (a clean leave or a reaped ghost).
-spec del_occupant(Room :: binary(), FullJid :: binary()) -> ok.
del_occupant(Room, FullJid) ->
    true = ets:delete(?TABLE, {occupant, Room, FullJid}),
    ok.

%% Forget every affiliation, loaded room and occupant (not the accounts or the log).
-spec clear_state() -> ok.
clear_state() ->
    ets:match_delete(?TABLE, {{aff, '_', '_'}, '_'}),
    ets:match_delete(?TABLE, {{room, '_'}, '_'}),
    ets:match_delete(?TABLE, {{occupant, '_', '_'}, '_'}),
    ok.

%% The full JIDs in the room.
-spec occupants(Room :: binary()) -> [binary()].
occupants(Room) ->
    [Full || {{occupant, R, Full}, _} <- ets:tab2list(?TABLE), R =:= Room].

%% The account no longer exists in the fake.
-spec forget_user(Jid :: binary()) -> ok.
forget_user(Jid) ->
    true = ets:delete(?TABLE, {pw, Jid}),
    ok.

-spec put_secret(binary()) -> ok.
put_secret(Secret) ->
    true = ets:insert(?TABLE, {{secret, Secret}, true}),
    ok.

-spec secrets() -> [binary()].
secrets() ->
    [Secret || {{secret, Secret}, _} <- ets:tab2list(?TABLE)].

%% Called from a logger handler: never crashes if the table is gone.
-spec log_event(term()) -> ok.
log_event(Event) ->
    try ets:insert(?TABLE, {{log, erlang:unique_integer([monotonic])}, Event}) of
        true -> ok
    catch
        error:badarg -> ok
    end.

-spec log_events() -> [term()].
log_events() ->
    [Event || {{log, _}, Event} <- ets:tab2list(?TABLE)].

%% Accounts registered and not removed (slice 4c-2).
-spec account_count() -> non_neg_integer().
account_count() ->
    length([K || {{pw, _} = K, _} <- ets:tab2list(?TABLE)]).

%%% Handler --------------------------------------------------------------------------------

-spec init(cowboy_req:req(), term()) -> {ok, cowboy_req:req(), term()}.
init(Req0, State) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    Auth = cowboy_req:header(<<"authorization">>, Req1, undefined),
    #{<<"query">> := Query, <<"variables">> := Vars} = json:decode(Body),
    Op = operation(Query),
    true = ets:insert(
        ?TABLE,
        {{call, erlang:unique_integer([monotonic])}, #{op => Op, auth => Auth, vars => Vars}}
    ),
    [{mode, Mode}] = ets:lookup(?TABLE, mode),
    Req = respond(Mode, Op, Vars, Req1),
    {ok, Req, State}.

operation(Query) ->
    Names = [
        {<<"registerUser">>, register},
        {<<"removeUser">>, remove},
        {<<"checkPassword">>, check},
        {<<"setUserAffiliation">>, set_member},
        {<<"createInstantRoom">>, create},
        {<<"changeRoomConfiguration">>, configure},
        {<<"exitRoom">>, exit},
        {<<"listRooms">>, list_rooms},
        {<<"listRoomAffiliations">>, list_affs},
        {<<"listRoomUsers">>, list_users},
        {<<"deleteRoom">>, delete_room}
    ],
    case [Op || {Name, Op} <- Names, binary:match(Query, Name) =/= nomatch] of
        [set_member] ->
            case binary:match(Query, <<"affiliation: NONE">>) of
                nomatch -> set_member;
                _ -> set_none
            end;
        [Op] ->
            Op;
        _ ->
            other
    end.

respond(unauthorized, _Op, _Vars, Req) ->
    reply(401, gql_error(<<"wrong_credentials">>), Req);
respond(http503, _Op, _Vars, Req) ->
    cowboy_req:reply(503, #{}, <<"upstream unavailable">>, Req);
respond(garbage, _Op, _Vars, Req) ->
    cowboy_req:reply(200, #{}, <<"<html>not json</html>">>, Req);
respond(list_503, Op, _Vars, Req) when Op =:= list_rooms; Op =:= list_affs; Op =:= list_users ->
    cowboy_req:reply(503, #{}, <<"upstream unavailable">>, Req);
respond(users_garbage, list_users, _Vars, Req) ->
    cowboy_req:reply(200, #{}, <<"<html>not json</html>">>, Req);
respond(slow_room, Op, Vars, Req) when
    Op =:= set_member; Op =:= create; Op =:= configure; Op =:= exit
->
    timer:sleep(?SLOW_MS),
    respond(ok, Op, Vars, Req);
respond({slow_for, Slow}, Op, #{<<"user">> := Slow} = Vars, Req) when
    Op =:= set_member; Op =:= set_none; Op =:= exit
->
    timer:sleep(?SLOW_MS),
    respond(ok, Op, Vars, Req);
respond(delete_503, delete_room, _Vars, Req) ->
    cowboy_req:reply(503, #{}, <<"upstream unavailable">>, Req);
respond(_Mode, delete_room, #{<<"room">> := Room}, Req) ->
    case ets:lookup(?TABLE, {room, Room}) of
        [] ->
            reply(200, gql_error(<<"room_not_found">>), Req);
        [_] ->
            true = ets:delete(?TABLE, {room, Room}),
            true = ets:match_delete(?TABLE, {{aff, Room, '_'}, '_'}),
            true = ets:match_delete(?TABLE, {{occupant, Room, '_'}, '_'}),
            reply(200, muc_data(<<"deleteRoom">>, <<"Room removed successfully">>), Req)
    end;
respond(none_503, set_none, _Vars, Req) ->
    cowboy_req:reply(503, #{}, <<"upstream unavailable">>, Req);
respond(slow_member, set_member, Vars, Req) ->
    timer:sleep(1000),
    respond(ok, set_member, Vars, Req);
respond(_Mode, set_none, #{<<"room">> := Room, <<"user">> := User}, Req) ->
    case ets:lookup(?TABLE, {room, Room}) of
        [] ->
            reply(200, gql_error(<<"room_not_found">>), Req);
        [_] ->
            true = ets:delete(?TABLE, {aff, Room, User}),
            kick(Room, User),
            reply(200, muc_data(<<"setUserAffiliation">>, <<"User affiliation set">>), Req)
    end;
respond(_Mode, set_member, #{<<"room">> := Room, <<"user">> := User}, Req) ->
    case ets:lookup(?TABLE, {room, Room}) of
        [] ->
            reply(200, gql_error(<<"room_not_found">>), Req);
        [_] ->
            true = ets:insert(?TABLE, {{aff, Room, User}, member}),
            reply(200, muc_data(<<"setUserAffiliation">>, <<"User affiliation set">>), Req)
    end;
respond(_Mode, list_rooms, _Vars, Req) ->
    Rooms = [#{<<"jid">> => R} || {{room, R}, _} <- ets:tab2list(?TABLE)],
    reply(
        200,
        muc_data(<<"listRooms">>, #{<<"rooms">> => Rooms}),
        Req
    );
respond(_Mode, list_affs, #{<<"room">> := Room}, Req) ->
    case ets:lookup(?TABLE, {room, Room}) of
        [] ->
            reply(200, gql_error(<<"room_not_found">>), Req);
        [_] ->
            [_, MucDomain] = binary:split(Room, <<"@">>),
            <<"muc.", Domain/binary>> = MucDomain,
            Owner = #{
                <<"jid">> => <<"nearby-rooms@", Domain/binary>>, <<"affiliation">> => <<"OWNER">>
            },
            Members = [
                #{<<"jid">> => U, <<"affiliation">> => <<"MEMBER">>}
             || {{aff, R, U}, _} <- ets:tab2list(?TABLE), R =:= Room
            ],
            reply(200, muc_data(<<"listRoomAffiliations">>, [Owner | Members]), Req)
    end;
respond(_Mode, list_users, #{<<"room">> := Room}, Req) ->
    case ets:lookup(?TABLE, {room, Room}) of
        [] ->
            reply(200, gql_error(<<"room_not_found">>), Req);
        [_] ->
            Users = [#{<<"jid">> => Full} || Full <- occupants(Room)],
            reply(200, muc_data(<<"listRoomUsers">>, Users), Req)
    end;
respond(owner_missing, create, _Vars, Req) ->
    reply(200, gql_error(<<"user_not_found">>), Req);
respond(_Mode, create, #{<<"room">> := Room, <<"owner">> := Owner}, Req) ->
    [Bare | _] = binary:split(Owner, <<"/">>),
    case ets:lookup(?TABLE, {pw, Bare}) of
        [] ->
            reply(200, gql_error(<<"user_not_found">>), Req);
        [_] ->
            true = ets:insert(?TABLE, {{room, Room}, loaded}),
            reply(200, muc_data(<<"createInstantRoom">>, #{<<"jid">> => Room}), Req)
    end;
respond(Mode, configure, #{<<"room">> := Room, <<"config">> := Config}, Req) ->
    case ets:lookup(?TABLE, {room, Room}) of
        [] ->
            reply(200, gql_error(<<"room_not_found">>), Req);
        [_] when Mode =:= configure_mismatch ->
            Flipped = Config#{<<"publicList">> => not maps:get(<<"publicList">>, Config)},
            reply(200, muc_data(<<"changeRoomConfiguration">>, Flipped), Req);
        [_] ->
            reply(200, muc_data(<<"changeRoomConfiguration">>, Config), Req)
    end;
respond(_Mode, exit, _Vars, Req) ->
    reply(200, muc_data(<<"exitRoom">>, <<"Exit room request sent">>), Req);
respond(full, register, _Vars, Req) ->
    reply(200, gql_error(<<"limit_per_domain_exceeded">>), Req);
respond(exists, register, _Vars, Req) ->
    reply(200, gql_error(<<"exists">>), Req);
respond(
    slow,
    register,
    #{<<"username">> := User, <<"domain">> := Domain, <<"password">> := Pw} = Vars,
    Req
) ->
    %% Like MongooseIM, the registration commits even if the client gave up waiting (the handler
    %% process dies when the client closes the connection, so the commit runs on its own).
    Jid = jid(User, Domain),
    _ = spawn(fun() ->
        timer:sleep(?SLOW_MS),
        ets:insert(?TABLE, {{pw, Jid}, Pw})
    end),
    timer:sleep(?SLOW_MS),
    respond(ok, register, Vars, Req);
respond(slow_check, check, Vars, Req) ->
    timer:sleep(?SLOW_MS),
    respond(ok, check, Vars, Req);
respond(Mode, check, #{<<"user">> := Jid, <<"password">> := Password}, Req) when
    Mode =:= ok; Mode =:= exists; Mode =:= slow
->
    case ets:lookup(?TABLE, {pw, Jid}) of
        [{_, Password}] -> reply(200, check_ok(true), Req);
        [{_, _Other}] -> reply(200, check_ok(false), Req);
        [] -> reply(200, check_missing(Jid, Password), Req)
    end;
respond(
    _Mode, register, #{<<"username">> := User, <<"domain">> := Domain, <<"password">> := Pw}, Req
) ->
    Jid = jid(User, Domain),
    true = ets:insert(?TABLE, {{pw, Jid}, Pw}),
    reply(
        200,
        #{
            <<"data">> => #{
                <<"account">> => #{
                    <<"registerUser">> => #{
                        <<"jid">> => Jid, <<"message">> => <<"User registered">>
                    }
                }
            }
        },
        Req
    );
%% Like MongooseIM: removing an account that does not exist (yet) is an error (code not_allowed,
%% which geo_xmpp_admin maps to not_found). Slice 4c-2 depends on this to model the race between a
%% slow register and the rollback removal.
respond(_Mode, remove, #{<<"user">> := Jid}, Req) ->
    case ets:take(?TABLE, {pw, Jid}) of
        [_] ->
            reply(
                200,
                #{<<"data">> => #{<<"account">> => #{<<"removeUser">> => #{<<"jid">> => Jid}}}},
                Req
            );
        [] ->
            reply(200, gql_error(<<"not_allowed">>), Req)
    end;
respond(_Mode, _Op, _Vars, Req) ->
    cowboy_req:reply(400, #{}, <<"unexpected">>, Req).

-spec is_loaded(binary()) -> boolean().
is_loaded(Room) ->
    ets:member(?TABLE, {room, Room}).

%% Revoking a membership kicks the user's occupants (status 321).
kick(Room, User) ->
    lists:foreach(
        fun(Full) ->
            [Bare | _] = binary:split(Full, <<"/">>),
            case Bare of
                User -> ets:delete(?TABLE, {occupant, Room, Full});
                _ -> ok
            end
        end,
        occupants(Room)
    ).

muc_data(Field, Value) ->
    #{<<"data">> => #{<<"muc">> => #{Field => Value}}}.

check_ok(Correct) ->
    #{<<"data">> => #{<<"account">> => #{<<"checkPassword">> => #{<<"correct">> => Correct}}}}.

%% 200 with an error whose message echoes the password, as MongooseIM 6.2.1 does.
check_missing(Jid, Password) ->
    #{
        <<"errors">> => [
            #{
                <<"message">> =>
                    <<"Password ", Password/binary, " for user ", Jid/binary, " does not exist">>,
                <<"extensions">> => #{<<"code">> => <<"user_does_not_exist">>}
            }
        ],
        <<"data">> => #{<<"account">> => #{<<"checkPassword">> => null}}
    }.

%% MongooseIM lowercases the localpart.
jid(User, Domain) ->
    <<(string:lowercase(User))/binary, "@", Domain/binary>>.

gql_error(Code) ->
    #{
        <<"errors">> => [#{<<"message">> => <<"x">>, <<"extensions">> => #{<<"code">> => Code}}],
        <<"data">> => #{<<"account">> => #{<<"registerUser">> => null}}
    }.

reply(Status, Map, Req) ->
    cowboy_req:reply(
        Status, #{<<"content-type">> => <<"application/json">>}, json:encode(Map), Req
    ).
