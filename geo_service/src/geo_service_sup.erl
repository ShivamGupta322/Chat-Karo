-module(geo_service_sup).
-behaviour(supervisor).

-export([start_link/1]).
-export([init/1]).

-type args() :: #{
    listen := geo_config:listen(),
    mongo := geo_config:mongo(),
    session := geo_config:session_cfg(),
    reconcile := geo_config:reconcile_cfg(),
    rate := geo_rate:cfg(),
    cleanup_delays_ms := [pos_integer(), ...],
    room_janitor := geo_config:room_janitor_cfg()
}.

-spec start_link(args()) -> supervisor:startlink_ret().
start_link(Args) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Args).

-spec init(args()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(#{
    listen := Listen,
    mongo := Mongo,
    session := Session,
    reconcile := Reconcile,
    rate := Rate,
    cleanup_delays_ms := CleanupDelays,
    room_janitor := Janitor
}) ->
    SupFlags = #{strategy => one_for_one, intensity => 5, period => 10},
    %% No per-cell processes (ADR-025).
    Children = [
        #{
            id => geo_mongo_sup,
            start => {geo_mongo_sup, start_link, [Mongo]},
            restart => permanent,
            shutdown => infinity,
            type => supervisor,
            modules => [geo_mongo_sup]
        },
        %% Rate limits and the jump check (ADR-026): owns the public geo_rate table that the request
        %% processes write. After geo_mongo_sup, before geo_membership and geo_http (the table must
        %% exist when the first request arrives). A restart empties it, which fails open.
        #{
            id => geo_rate,
            start => {geo_rate, start_link, [Rate]},
            restart => permanent,
            shutdown => 5000,
            type => worker
        },
        %% ETS owner + per-user lock for "one cell-room membership per user" (ADR-021). Before
        %% geo_http so the table exists when the first locate arrives.
        #{
            id => geo_membership,
            start => {geo_membership, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker
        },
        %% Membership reconciliation (ADR-022) and lifecycle (ADR-027): sweeps on start, on load,
        %% after a geo_membership restart and periodically; the membership expiry tick. After
        %% geo_membership (it requests a sweep from its init/1 and it is the table the reconciler
        %% reads), before geo_http. Never blocks startup.
        #{
            id => geo_reconcile,
            start => {geo_reconcile, start_link, [reconcile_cfg(Session, Reconcile)]},
            restart => permanent,
            shutdown => 5000,
            type => worker
        },
        %% Delayed removal of sign-up orphan accounts (ADR-027, slice 4c-2): geo_session hands it a
        %% localpart when a failed registration's immediate rollback removed nothing. Before geo_http.
        #{
            id => geo_account_cleanup,
            start => {geo_account_cleanup, start_link, [cleanup_cfg(Session, CleanupDelays)]},
            restart => permanent,
            shutdown => 5000,
            type => worker
        },
        %% Idle room retirement (ADR-028, slice 4d-1): one timer, Mongo-driven. Before geo_http.
        #{
            id => geo_room_janitor,
            start => {geo_room_janitor, start_link, [janitor_cfg(Session, Janitor)]},
            restart => permanent,
            shutdown => 5000,
            type => worker
        },
        geo_http:child_spec(Listen, Session)
    ],
    {ok, {SupFlags, Children}}.

-spec reconcile_cfg(geo_config:session_cfg(), geo_config:reconcile_cfg()) -> geo_reconcile:cfg().
reconcile_cfg(
    #{admin := Admin, xmpp_domain := Domain, muc_domain := MucDomain, room_owner := Owner},
    #{
        start_delay_ms := Delay,
        sweep_interval_ms := Sweep,
        expiry_ms := Expiry,
        expiry_tick_ms := Tick,
        max_rows := MaxRows
    }
) ->
    #{
        admin => Admin,
        xmpp_domain => Domain,
        muc_domain => MucDomain,
        room_owner => Owner,
        start_delay_ms => Delay,
        sweep_interval_ms => Sweep,
        expiry_ms => Expiry,
        expiry_tick_ms => Tick,
        max_rows => MaxRows
    }.

-spec janitor_cfg(geo_config:session_cfg(), geo_config:room_janitor_cfg()) ->
    geo_room_janitor:cfg().
janitor_cfg(
    #{admin := Admin, xmpp_domain := Domain, muc_domain := MucDomain, room_owner := Owner},
    #{idle_ms := Idle, interval_ms := Interval}
) ->
    #{
        admin => Admin,
        xmpp_domain => Domain,
        muc_domain => MucDomain,
        room_owner => Owner,
        idle_ms => Idle,
        interval_ms => Interval
    }.

-spec cleanup_cfg(geo_config:session_cfg(), [pos_integer(), ...]) -> geo_account_cleanup:cfg().
cleanup_cfg(#{admin := Admin, xmpp_domain := Domain}, Delays) ->
    #{admin => Admin, xmpp_domain => Domain, delays_ms => Delays}.
