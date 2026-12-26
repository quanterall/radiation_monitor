%%% A prediction point as an eSE entity: one light owner per point, stepped by eSE's clock
%%% (realtime, one step a minute, simulation time = unix time).
%%%
%%% On a step the point recomputes its forecast when the plume run or the hour changed
%%% (radmon_forecast; the full forecast goes to radmon_forecasts, the owner keeps its peak).
%%% Its limits: a forecast reaching "low" (warning) or "elevated" and above (critical), and a
%%% plume reaching it (warning); any of them makes the point degraded.
%%%
%%% Its one actuation is publish_alert. Its procedure "alert-on-forecast" proposes one when the
%%% forecast's level rises above the standing one: the last alert's, lowered whenever the forecast
%%% falls below it, so a later rise alerts again. eSE's Safety Validator decides it with
%%% radmon_alert_rules (minimum level, no repeat within the cooldown), so alerts cannot storm; a
%%% rise within the cooldown waits for its end and is proposed then, if it still holds.
-module(radmon_point_entity).
-behaviour(ese_entity).

-export([init/1, telemetry/2, fault/2, limits/1, severity/1, valid/1, actions/0, validator_state/1,
         start_action/5, hold/1, advance/3, step_actions/2, report/2, summary/1, physics_state/1,
         limit_defaults/0, aggregate0/0, aggregate_merge/2, cluster_goal/2, procedures/0, plural/0,
         action_rejected/4, incident_prompt/2, incident_rules/1, validator_route/0]).
-export([rank/1]).

-define(LEVELS, [none, low, elevated, high, critical]).

init(Spec) ->
    {ok, #{point => maps:with([id, name, lat, lng, created], Spec),
           key => undefined, peak => #{level => none, max => 0.0, t => 0}, plume => false,
           last_alert => #{level => none, sim_ns => 0}, standing => none, alerts => 0, rejected => null}}.

telemetry(_Sample, D) -> D.

fault(_, D) -> D.

limits(#{peak := #{level := L}, plume := Plume}) ->
    R = rank(L),
    [K || {K, true} <- [{forecast_low, R =:= 1}, {forecast_elevated, R >= 2}, {plume_reaching, Plume}]].

severity(forecast_elevated) -> critical;
severity(_) -> warning.

valid(#{peak := #{max := M}}) -> is_number(M).

actions() -> [publish_alert].

validator_state(#{peak := P, last_alert := A}) -> #{peak => P, last_alert => A}.

%% Alerts of different points never decide anything together.
validator_route() -> entity.

start_action(#{decision := approved}, publish_alert, Payload, #{id := Id, sim_ns := Now},
             #{point := Pt, alerts := N} = D) ->
    radmon_alerts:publish(Now, Id, maps:merge(maps:with([name, lat, lng], Pt), Payload)),
    L = maps:get(level, Payload),
    D#{last_alert := #{level => L, sim_ns => Now}, standing := L, alerts := N + 1};
start_action(_, _, _, _, D) -> D.

hold(D) -> D.

advance(#{}, ToNs, #{point := Pt, key := Key, standing := St} = D) ->
    Meta = radmon_plume:meta(),
    Hour = (ToNs div 1_000_000_000) div 3600,
    New = {case Meta of undefined -> 0; _ -> maps:get(version, Meta) end, Hour},
    case New =:= Key of
        true -> {ok, D};
        false ->
            Fc = radmon_forecast:compute(Pt, Meta),
            ets:insert(radmon_forecasts, {maps:get(id, Pt), Fc}),
            #{level := L} = Peak = maps:get(peak, Fc),
            {ok, D#{key := New, peak := Peak, plume := maps:get(affected_by, Fc) =/= [],
                    standing := lower(L, St)}}
    end.

step_actions(#{lifecycle := Lc, id := Id, version := Ver, sim_ns := Now},
             #{peak := #{level := L, max := M, t := T}, last_alert := Last, standing := St})
  when Lc =/= safe_hold ->
    case rank(L) > rank(St)
         andalso not radmon_alert_rules:repeat(L, Last, Now, ese_safety:policy()) of
        true ->
            Key = iolist_to_binary(["alert/", Id, "/", atom_to_binary(L), "/", integer_to_binary(Ver)]),
            [#{procedure => <<"alert-on-forecast">>, version => 1, key => Key, type => publish_alert,
               payload => #{level => L, max => M, peak_t => T},
               event => {alert_proposed, #{level => L}}}];
        false -> []
    end;
step_actions(_, _) -> [].

action_rejected(_Ctx, #{type := Type}, Reasons, D) -> D#{rejected := #{type => Type, reasons => Reasons}}.

report(_Ctx, #{peak := #{level := L, max := M}, plume := P}) ->
    #{levels => #{L => 1}, max_usv => M, plume_points => case P of true -> 1; false -> 0 end}.

summary(#{point := Pt, peak := P, plume := Pl, last_alert := A, alerts := N}) ->
    #{point => Pt, peak => P, plume => Pl, last_alert => A, alerts => N}.

physics_state(#{peak := P}) -> P.

limit_defaults() -> #{}.

aggregate0() -> #{levels => #{}, max_usv => 0.0, plume_points => 0}.

aggregate_merge(A, B) ->
    #{levels => maps:merge_with(fun(_, X, Y) -> X + Y end,
                                maps:get(levels, A, #{}), maps:get(levels, B, #{})),
      max_usv => max(maps:get(max_usv, A, 0.0), maps:get(max_usv, B, 0.0)),
      plume_points => maps:get(plume_points, A, 0) + maps:get(plume_points, B, 0)}.

cluster_goal(Goal, _Latest) -> Goal.

procedures() ->
    [#{id => <<"alert-on-forecast">>, version => 1,
       purpose => <<"publish an alert when a point's forecast level rises">>,
       params => #{}, evidence => #{min_shadow_decisions => 1, min_executions => 1,
                                    max_failure_rate => 1.0, max_safety_violations => 0},
       status => active, approvals => [#{by => <<"installation">>, scripted => true, for => active}],
       previous => none}].

plural() -> "points".

incident_prompt(Mgr, Agg) ->
    iolist_to_binary(io_lib:format(
        "Radiation forecast incident in region ~s: ~p. Which points are affected, how high, and is a "
        "plume involved? Answer in three sentences for an operator.", [Mgr, Agg])).

incident_rules(#{n := N, degraded := Dg} = Agg) ->
    iolist_to_binary(io_lib:format("~p of ~p points have a raised forecast; highest ~.3f µSv/h; "
                                   "~p reached by a plume.",
                                   [Dg, N, float(maps:get(max_usv, Agg, 0.0)),
                                    maps:get(plume_points, Agg, 0)]));
incident_rules(_) -> <<"points with raised forecasts">>.

lower(A, B) -> case rank(A) < rank(B) of true -> A; false -> B end.

rank(L) -> rank(L, ?LEVELS, 0).
rank(L, [L | _], I) -> I;
rank(L, [_ | T], I) -> rank(L, T, I + 1);
rank(_, [], _) -> 0.
