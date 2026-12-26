%%% What eSE's Safety Validator checks before a point publishes an alert:
%%%   below_min_level  the level is under the policy's minimum
%%%   repeat           the last alert had this level or higher and is within the cooldown
%%%   malformed        not an alert
-module(radmon_alert_rules).
-behaviour(ese_rules).

-export([default_policy/0, schema/2, checks/4, violations/0, repeat/4]).

default_policy() ->
    #{version => <<"radmon-alerts-1">>, min_level => low, cooldown_s => 6 * 3600}.

schema(#{type := publish_alert, payload := #{level := L, max := M}, deadline_sim_ns := Dl}, _P)
  when is_atom(L), is_number(M), is_integer(Dl) ->
    {ok, L};
schema(_, _) -> {error, [malformed]}.

checks(_Req, #{sim_ns := Now, last_alert := #{level := Last} = LastAlert}, L, P) ->
    R = radmon_point_entity:rank(L),
    {[C || {C, true} <- [{below_min_level, R < radmon_point_entity:rank(maps:get(min_level, P))},
                         {repeat, repeat(L, LastAlert, Now, P)}]],
     #{level => L, last_level => Last}}.

%% The point asks this too, so that it doesn't propose what would be refused.
repeat(L, #{level := Last, sim_ns := At}, Now, P) ->
    radmon_point_entity:rank(L) =< radmon_point_entity:rank(Last)
        andalso Now - At < maps:get(cooldown_s, P) * 1_000_000_000.

violations() -> [malformed].
