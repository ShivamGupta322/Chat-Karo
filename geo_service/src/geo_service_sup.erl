-module(geo_service_sup).
-behaviour(supervisor).

-export([start_link/1]).
-export([init/1]).

-type args() :: #{
    listen := geo_config:listen(),
    mongo := geo_config:mongo(),
    session := geo_config:session_cfg(),
    reconcile := geo_config:reconcile_cfg()
}.

-spec start_link(args()) -> supervisor:startlink_ret().
start_link(Args) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Args).

-spec init(args()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(#{listen := Listen, mongo := Mongo, session := Session, reconcile := Reconcile}) ->
    SupFlags = #{strategy => one_for_one, intensity => 5, period => 10},
    %% The other children from docs/ARCHITECTURE.md (rate limiter, room supervisor, registry)
    %% arrive in later slices.
    Children = [
        #{
            id => geo_mongo_sup,
            start => {geo_mongo_sup, start_link, [Mongo]},
            restart => permanent,
            shutdown => infinity,
            type => supervisor,
            modules => [geo_mongo_sup]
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
        %% Membership reconciliation (ADR-022): sweeps on start, on load and after a
        %% geo_membership restart. After geo_membership (it requests a sweep from its init/1 and
        %% it is the table the reconciler reads), before geo_http. Never blocks startup.
        #{
            id => geo_reconcile,
            start => {geo_reconcile, start_link, [reconcile_cfg(Session, Reconcile)]},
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
    #{start_delay_ms := Delay}
) ->
    #{
        admin => Admin,
        xmpp_domain => Domain,
        muc_domain => MucDomain,
        room_owner => Owner,
        start_delay_ms => Delay
    }.
