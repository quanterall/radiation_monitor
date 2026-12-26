%% The alert path through eSE: a point whose forecast is "elevated" is degraded, its procedure
%% proposes publish_alert, the Safety Validator approves it once, and refuses a repeat.
-module(radmon_swarm_tests).
-include_lib("eunit/include/eunit.hrl").

-define(S, 1_000_000_000).

alert_path_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) -> [fun alert_once/0, {timeout, 60, fun realert/0}] end}.

setup() ->
    [application:set_env(ese, K, V) || {K, V} <- [{entity, radmon_point_entity},
                                                  {safety_rules, radmon_alert_rules},
                                                  {partitions, 2}, {metrics, false}]],
    %% what radmon_forecast reads: one official station at 0.8 µSv/h next to the point
    ets:new(radmon_stations, [named_table, public, set]),
    ets:insert(radmon_stations, {<<"S">>, #{id => <<"S">>, lat => 45.0, lng => 10.0, usv_h => 0.8,
                                           baseline => 0.8, quality => 1.0, excess => 0.0}}),
    ets:new(radmon_plume, [named_table, public, set]),
    ets:new(radmon_forecasts, [named_table, public, set]),
    ok = radmon_alerts:init(),
    {ok, Sup} = ese_sup:start_link(),
    unlink(Sup),
    {ok, C} = ese_clock:start_link(#{run_id => <<"t">>, step_ns => 60 * ?S, start_ns => 0}),
    unlink(C),
    Sup.

cleanup(Sup) ->
    catch ese_clock:stop(),
    exit(Sup, shutdown),
    [catch ets:delete(T) || T <- [radmon_stations, radmon_plume, radmon_forecasts, radmon_alerts]],
    ok.

alert_once() ->
    {ok, _} = ese:start_entity(#{id => <<"p1">>, sim_ns => 0, name => <<"P">>, lat => 45.01, lng => 10.01}),
    {ok, _} = ese_clock:step(1),          %% forecast computed: elevated → degraded
    {ok, _} = ese_clock:step(1),          %% procedure proposes, validator approves
    {ok, _} = ese_clock:step(3),          %% no repeat at the same level
    Status = gen_server:call(ese:whereis(<<"p1">>), status),
    ?assertMatch(#{lifecycle := degraded}, Status),
    ?assertMatch([#{id := <<"p1">>, level := elevated}], radmon_alerts:recent(10)).

%% Falls and rises again: off the current list at once, re-alerted after the cooldown, once.
realert() ->
    ?assertMatch([#{level := elevated}], radmon_alerts:current()),
    dose(0.4),                            %% still raised, lower: listed as it is now
    ?assertMatch([#{id := <<"p1">>, level := low, max := 0.4}], radmon_alerts:current()),
    dose(0.1),
    ?assertEqual([], radmon_alerts:current()),
    ?assertMatch([#{level := elevated, max := 0.8}], radmon_alerts:recent(10)),
    dose(0.8),                            %% within the cooldown: listed, not published again
    ?assertEqual(1, length(radmon_alerts:recent(10))),
    ?assertMatch([#{level := elevated}], radmon_alerts:current()),
    {ok, _} = ese_clock:step(6 * 60),     %% it still holds when the cooldown ends
    ?assertEqual(2, length(radmon_alerts:recent(10))),
    ?assertMatch([_], radmon_alerts:current()),
    {ok, _} = ese_clock:step(7 * 60),     %% never fell: no reminder
    ?assertEqual(2, length(radmon_alerts:recent(10))).

%% The station's new level, seen by the point at its next hour.
dose(U) ->
    [{K, S}] = ets:lookup(radmon_stations, <<"S">>),
    ets:insert(radmon_stations, {K, S#{usv_h := U, baseline := U}}),
    {ok, _} = ese_clock:step(61).

rules_test() ->
    P = radmon_alert_rules:default_policy(),
    St = fun(Last, AtS) -> #{sim_ns => 10 * 3600 * ?S, last_alert => #{level => Last, sim_ns => AtS * ?S}} end,
    ?assertMatch({[], _}, radmon_alert_rules:checks(#{}, St(none, 0), elevated, P)),
    ?assertMatch({[repeat], _}, radmon_alert_rules:checks(#{}, St(elevated, 9 * 3600), elevated, P)),
    ?assertMatch({[], _}, radmon_alert_rules:checks(#{}, St(low, 9 * 3600), elevated, P)),
    ?assertMatch({[], _}, radmon_alert_rules:checks(#{}, St(elevated, 0), elevated, P)),
    ?assertMatch({[below_min_level], _}, radmon_alert_rules:checks(#{}, St(none, 0), none, P)).
