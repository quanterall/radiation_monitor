%%% Runs a release simulation on eSE, on a node of its own.
%%%
%%% eSE allows one domain and one clock per node, and this node's eSE runs the forecast points on
%%% a realtime clock. A simulation therefore starts a peer node (OTP peer, connected over its
%%% standard input and output: no distribution or epmd needed), gives it the weather field and
%%% the terrain, and runs there:
%%%   - eSE with radmon_src_entity as its domain, one partition per scheduler
%%%   - one entity per source and wind variant (5 variants), each with its own particles
%%%   - an event-driven clock stepping 3 hours at a time: every entity advances in parallel,
%%%     the clock waits for all (eSE's barrier), then the step's frames are merged
%%%   - one cluster manager over all entities, adding up the totals each step
%%% The peer stops when the run ends. Being a separate node, it can later run on another machine.
-module(radmon_sim_node).

-export([run/4, remote_run/4, merge/3]).

-define(FRAME_S, 10800).
-define(S, 1_000_000_000).

%% Specs: the sources' specs (each a full single-source spec with t0 and hours).
run(Field, Terrain, Specs, Opts) ->
    {ok, Peer, _} = peer:start_link(#{connection => standard_io, exec => erl_exec(),
                                      args => boot_args() ++ ["-pa" | code:get_path()]}),
    try peer:call(Peer, ?MODULE, remote_run, [Field, Terrain, Specs, Opts], infinity)
    after peer:stop(Peer)
    end.

%% Inside a release erl has no default boot file (it looks for bin/start.boot): use the
%% release's start_clean; a normal OTP install needs nothing.
boot_args() ->
    case filelib:wildcard(filename:join([code:root_dir(), "releases", "*", "start_clean.boot"])) of
        [Boot | _] -> ["-boot", filename:rootname(Boot)];
        [] -> []
    end.

erl_exec() ->
    Erl = filename:join([code:root_dir(), "erts-" ++ erlang:system_info(version), "bin", "erl"]),
    case filelib:is_regular(Erl) of
        true -> Erl;
        false -> os:find_executable("erl")
    end.

%% On the peer node.
remote_run(Field, Terrain, Specs, Opts) ->
    Started = erlang:monotonic_time(millisecond),
    persistent_term:put({radmon_wind, field}, Field),
    radmon_terrain:put(Terrain),
    {ok, _} = application:ensure_all_started(crypto),
    Parts = erlang:system_info(schedulers_online),
    [application:set_env(ese, K, V) || {K, V} <- [{entity, radmon_src_entity}, {safety_rules, radmon_src_rules},
                                                  {partitions, Parts}, {metrics, false},
                                                  {snapshot_interval_s, 86400}]],
    ets:new(radmon_sim_frames, [named_table, public, set, {write_concurrency, true}]),
    {ok, _Sup} = ese_sup:start_link(),
    #{t0 := T0, hours := Hours} = hd(Specs),
    {ok, _} = ese_clock:start_link(#{run_id => <<"sim">>, step_ns => ?FRAME_S * ?S, start_ns => T0 * ?S}),
    Members = lists:enumerate(radmon_dispersion:ensemble()),
    NEnt = length(Specs) * length(Members),
    N = maps:get(particles, Opts, max(200, 4000 div length(Specs))),
    Sample = max(4, 2000 div NEnt),
    Entities = [{iolist_to_binary(io_lib:format("s~b-m~b", [Si, Mi])), Spec#{sample => Sample}, Mem, Si, Mi}
                || {Si, Spec} <- lists:enumerate(Specs), {Mi, Mem} <- Members],
    Ids = [Id || {Id, _, _, _, _} <- Entities],
    {ok, _} = ese_mgr_sup:start_mgr(#{id => <<"sim">>, level => cluster, parent => undefined,
                                      children => Ids, child_kind => entity, epoch => 1}),
    [{ok, _} = ese:start_entity(#{id => Id, sim_ns => T0 * ?S, cluster_mgr => <<"sim">>, manager_epoch => 1,
                                  source => Spec, member => Mem, seed => {Si, Mi, erlang:phash2(T0)}, n => N})
     || {Id, Spec, Mem, Si, Mi} <- Entities],
    Steps = Hours * 3600 div ?FRAME_S,
    %% the clock steps at whole multiples of 3 h, the run starts on the hour: step until past its end
    step_until((T0 + Hours * 3600) * ?S),
    Contribs = [{Spec, [frame_of(Id, K) || K <- lists:seq(0, Steps)]} || {Id, Spec, _, _, _} <- Entities],
    Latest = maps:get(latest, ese_mgr:info(<<"sim">>), undefined),
    {merge(Contribs, length(Members), lists:sum([A || #{activity_bq := A} <- Specs]) / 1.0e15),
     #{entities => NEnt, partitions => Parts, particles_per_entity => N, steps => Steps,
       seconds => (erlang:monotonic_time(millisecond) - Started) / 1000,
       %% each entity carries its source's whole activity for one wind variant: / variants
       manager_totals => case Latest of
                             {_, Agg, _} -> maps:map(fun(n, V) -> V; (_, V) -> V / length(Members) end,
                                                     maps:with([airborne_bq, deposited_bq, left_bq, n], Agg));
                             _ -> null
                         end}}.

step_until(EndNs) ->
    case maps:get(sim_ns, ese_clock:now()) < EndNs of
        true -> {ok, _} = ese_clock:step(1), step_until(EndNs);
        false -> ok
    end.

frame_of(Id, K) ->
    case ets:lookup(radmon_sim_frames, {Id, K}) of
        [{_, Fr}] -> Fr;
        [] -> #{t => 0, air => #{}, ground => #{}, airborne_bq => 0.0, left_bq => 0.0, pts => []}
    end.

%% The frames of all entities merged, in radmon_sims' frame format. Each entity is one member of
%% its source: its air and ground count 1/NM; its dose uses its own nuclide's coefficients, so
%% sources of different nuclides add up correctly.
-define(MIN_CELL_USVH_PER_PBQ, 1.0e-6).
-define(MIN_CELL_BQM2_PER_PBQ, 1.0).

merge(Contribs, NM, Pbq) ->
    NF = length(element(2, hd(Contribs))),
    [begin
         Frs = [{Spec, lists:nth(K, Fs)} || {Spec, Fs} <- Contribs],
         Cells0 = lists:foldl(fun({#{nuclide := #{dcf_air := Fa, dcf_ground := Fg}}, Fr}, Acc0) ->
             Acc1 = maps:fold(fun(C, A0, Acc) ->
                 A = A0 / NM,
                 add(C, {A, 0.0, A * Fa * 3.6e9}, Acc)
             end, Acc0, maps:get(air, Fr)),
             maps:fold(fun(C, G0, Acc) ->
                 G = G0 / NM / radmon_sim_task:cell_area(C),
                 add(C, {0.0, G, G * Fg * 3.6e9}, Acc)
             end, Acc1, maps:get(ground, Fr))
         end, #{}, Frs),
         Cells = [begin {La, Lo} = radmon_sim_task:cell_center(C), {La, Lo, D, A, G} end
                  || {C, {A, G, D}} <- maps:to_list(Cells0),
                     D >= ?MIN_CELL_USVH_PER_PBQ * Pbq orelse G >= ?MIN_CELL_BQM2_PER_PBQ * Pbq],
         T = lists:max([maps:get(t, Fr) || {_, Fr} <- Frs]),
         #{t => T, cells => Cells,
           particles => [{round(La * 1000) / 1000, round(Lo * 1000) / 1000, In}
                         || {_, Fr} <- Frs, {La, Lo, In} <- maps:get(pts, Fr, [])],
           airborne_bq => lists:sum([maps:get(airborne_bq, Fr) || {_, Fr} <- Frs]) / NM,
           left_bq => lists:sum([maps:get(left_bq, Fr, 0.0) || {_, Fr} <- Frs]) / NM,
           deposited_bq => lists:sum([lists:sum(maps:values(maps:get(ground, Fr))) || {_, Fr} <- Frs]) / NM}
     end || K <- lists:seq(1, NF)].

add(C, {A, G, D}, Acc) ->
    maps:update_with(C, fun({A0, G0, D0}) -> {A0 + A, G0 + G, D0 + D} end, {A, G, D}, Acc).
