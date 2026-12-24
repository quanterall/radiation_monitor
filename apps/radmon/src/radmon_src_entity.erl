%%% A release source under one wind variant, as an eSE entity (the simulation node's domain):
%%% its light owner holds the source's particles, ground and random stream (radmon_sim_task's
%%% state) and advances them on each step of the simulation clock. eSE runs the owners in its
%%% partitions in parallel, so many sources share all cores, and waits for every one to reach
%%% each 3-hour mark. A step's frame goes to the radmon_sim_frames table; the totals go to the
%%% cluster manager, which adds them up (report/aggregate).
%%%
%%% The weather field and the terrain are read from the node's persistent_term on each step,
%%% never kept in the state, so the owner's snapshots stay small.
-module(radmon_src_entity).
-behaviour(ese_entity).

-export([init/1, telemetry/2, fault/2, limits/1, severity/1, valid/1, actions/0, validator_state/1,
         start_action/5, hold/1, advance/3, step_actions/2, report/2, summary/1, physics_state/1,
         limit_defaults/0, aggregate0/0, aggregate_merge/2, cluster_goal/2, procedures/0, plural/0,
         validator_route/0]).

-define(FRAMES, radmon_sim_frames).
-define(S, 1_000_000_000).

init(#{id := Id, source := Spec, member := Member, seed := Seed, n := N}) ->
    St = radmon_sim_task:new(radmon_wind:field(), Spec, Member, Seed, N, N),
    {ok, #{id => Id, st => St, totals => aggregate0()}}.

advance(_Ctx, ToNs, #{id := Id, st := St} = D) ->
    {Frames, St1} = radmon_sim_task:take_frames(
                      radmon_sim_task:advance(St, ToNs div ?S, radmon_wind:field())),
    #{spec := #{t0 := T0}} = St1,
    [ets:insert(?FRAMES, {{Id, (T - T0) div 10800}, Fr}) || #{t := T} = Fr <- Frames],
    Totals = case Frames of
                 [] -> maps:get(totals, D);
                 _ -> #{airborne_bq := Ab, ground := G, left_bq := L} = lists:last(Frames),
                      #{airborne_bq => Ab, deposited_bq => lists:sum(maps:values(G)), left_bq => L}
             end,
    {ok, D#{st := St1, totals := Totals}}.

report(_Ctx, #{totals := T}) -> T.
summary(#{totals := T}) -> T.
physics_state(#{totals := T}) -> T.

aggregate0() -> #{airborne_bq => 0.0, deposited_bq => 0.0, left_bq => 0.0}.
aggregate_merge(A, B) ->
    maps:from_list([{K, maps:get(K, A, 0.0) + maps:get(K, B, 0.0)} || K <- [airborne_bq, deposited_bq, left_bq]]).

%% A source decides nothing: no limits, no actuations, no procedures.
telemetry(_Sample, D) -> D.
fault(_Fault, D) -> D.
limits(_D) -> [].
severity(_Key) -> warning.
valid(_D) -> true.
actions() -> [].
validator_state(_D) -> #{}.
validator_route() -> entity.
start_action(_Verdict, _Type, _Payload, _Ctx, D) -> D.
hold(D) -> D.
step_actions(_Ctx, _D) -> [].
limit_defaults() -> #{}.
cluster_goal(Goal, _Latest) -> Goal.
procedures() -> [].
plural() -> "sources".
