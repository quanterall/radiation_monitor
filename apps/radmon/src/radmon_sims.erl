%%% Release simulations ("what if a source were here"): validated, run one at a time as PQCF
%%% tasks (radmon_sim_task: 5 wind members × 4 batches of particles, through pq_rexec on
%%% this node or the nodes of plume_exec), merged into the ensemble mean, and kept in ETS
%%% (the last 10 runs), each also saved in the data directory (sims/<id>.bin) and loaded back
%%% on start, so a restart keeps them and shared ?sim= links keep working.
%%%
%%% A run's result:
%%%   meta    spec, status, times, totals per frame (largest added dose rate, airborne and
%%%           deposited activity)
%%%   frames  every 3 h, the 0.5° cells with their air concentration (Bq/m^3), ground
%%%           deposition (Bq/m^2) and added dose rate (µSv/h: cloud + ground, FGR-12)
%%%   points  each forecast point's added dose rate over time, its peak, and when the plume
%%%           first reaches it (0.01 µSv/h)
-module(radmon_sims).
-behaviour(gen_server).

-export([start_link/0, start/1, list/0, get/1, frame/2, particles/1, validate/1, merge/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, radmon_sims).
-define(KEEP, 10).
-define(MEMBERS, 5).
-define(BATCHES, 4).
-define(PARTICLES_PER_BATCH, 1000).
-define(ARRIVAL_USVH, 0.01).
%% Cells kept: down to 10^-6 of what a 1 PBq release gives near its source, scaled with the
%% activity, so a small release still shows its whole plume.
-define(MIN_CELL_USVH_PER_PBQ, 1.0e-6).
-define(MIN_CELL_BQM2_PER_PBQ, 1.0).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

start(Params) -> gen_server:call(?MODULE, {start, Params}).

list() ->
    lists:sort(fun(#{created := A}, #{created := B}) -> A > B end,
               [M || {{meta, _}, M} <- ets:tab2list(?TAB)]).

get(Id) ->
    case ets:lookup(?TAB, {meta, Id}) of
        [{_, M}] -> {ok, M};
        []       -> not_found
    end.

%% Every frame's particles in one JSON document, encoded when the run finished, for playback:
%% {"t": [unix s...], "frames": [[lat, lng, near-ground 1|0, lat, lng, ...], ...]}
particles(Id) ->
    case ets:lookup(?TAB, {particles, Id}) of
        [{_, Json}] -> {ok, Json};
        []          -> not_found
    end.

frame(Id, K) ->
    case ets:lookup(?TAB, {frame, Id, K}) of
        [{_, Fr}] -> {ok, Fr};
        []        -> not_found
    end.

%% ── Validation ────────────────────────────────────────────────────────────

-define(MAX_SOURCES, 50).

%% One source (lat, lng at the top) or several ("sources": [{lat, lng, and optionally nuclide,
%% activity_bq, release_hours, height_m, start_hours}]); a source's missing fields come from the
%% top. Result: the run's spec, with a list of full single-source specs in sources.
validate(#{} = P) ->
    Hours = round(num(maps:get(<<"hours">>, P, 240), 240)),     %% up to 30 days
    Srcs = case maps:get(<<"sources">>, P, undefined) of
               L when is_list(L), L =/= [] -> L;
               _ -> [maps:with([<<"lat">>, <<"lng">>], P)]
           end,
    Checks = [{too_many_sources, length(Srcs) > ?MAX_SOURCES},
              {hours_out_of_range, Hours < 6 orelse Hours > 720}],
    case [E || {E, true} <- Checks] of
        [E | _] -> {error, E};
        [] ->
            case collect([source(maps:merge(maps:without([<<"sources">>], P), S), Hours) || S <- Srcs]) of
                {ok, [First | _] = Specs} ->
                    {ok, First#{hours => Hours, sources => Specs,
                                activity_bq => lists:sum([A || #{activity_bq := A} <- Specs]),
                                terrain => maps:get(<<"terrain">>, P, true) =/= false}};
                E -> E
            end
    end;
validate(_) -> {error, bad_request}.

collect(Rs) ->
    case [E || {error, _} = E <- Rs] of
        [E | _] -> E;
        [] -> {ok, [S || {ok, S} <- Rs]}
    end.

source(#{<<"lat">> := La, <<"lng">> := Lo, <<"nuclide">> := NuId, <<"activity_bq">> := Q} = P, Hours)
  when is_number(La), is_number(Lo), is_number(Q) ->
    RelH = num(maps:get(<<"release_hours">>, P, 6), 6),
    Height = num(maps:get(<<"height_m">>, P, 50), 50),
    StartH = num(maps:get(<<"start_hours">>, P, 0), 0),
    Checks = [{outside_region, not radmon_config:in_region(float(La), float(Lo))},
              {activity_out_of_range, Q < 1.0e6 orelse Q > 1.0e20},
              {release_hours_out_of_range, RelH < 0 orelse RelH > 240},
              {height_out_of_range, Height < 0 orelse Height > 3000},
              {start_out_of_range, StartH < 0 orelse StartH >= Hours}],
    case [E || {E, true} <- Checks] of
        [E | _] -> {error, E};
        [] ->
            case radmon_nuclides:get(NuId) of
                {ok, Nu} ->
                    {ok, #{lat => float(La), lng => float(Lo), nuclide => Nu,
                           terrain => maps:get(<<"terrain">>, P, true) =/= false,
                           activity_bq => float(Q), release_s => max(600.0, RelH * 3600.0),
                           height_m => float(Height), hours => Hours, start_s => round(StartH * 3600)}};
                E -> E
            end
    end;
source(_, _) -> {error, bad_source}.

num(X, _) when is_number(X) -> X;
num(_, D) -> D.

%% ── gen_server ────────────────────────────────────────────────────────────

init([]) ->
    ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]),
    load_saved(),
    {ok, #{running => undefined}}.

dir() -> filename:join(radmon_config:data_dir(), "sims").

%% The saved runs, newest first, up to ?KEEP; older files are removed.
load_saved() ->
    Files = lists:reverse(lists:sort([{filelib:last_modified(F), F}
                                      || F <- filelib:wildcard(filename:join(dir(), "*.bin"))])),
    {Keep, Drop} = lists:split(min(?KEEP, length(Files)), Files),
    [file:delete(F) || {_, F} <- Drop],
    N = length([ok || {_, F} <- Keep, load_one(F) =:= ok]),
    N > 0 andalso logger:info("[sim] ~b saved simulation(s) loaded", [N]),
    ok.

load_one(F) ->
    try
        {ok, Bin} = file:read_file(F),
        {Meta, Rows} = binary_to_term(Bin, [safe]),
        ets:insert(?TAB, [{{meta, maps:get(id, Meta)}, Meta} | Rows]),
        ok
    catch _:_ -> file:delete(F), error
    end.

save(Id) ->
    [{_, Meta}] = ets:lookup(?TAB, {meta, Id}),
    Rows = ets:match_object(?TAB, {{frame, Id, '_'}, '_'}) ++ ets:lookup(?TAB, {particles, Id}),
    ok = filelib:ensure_path(dir()),
    file:write_file(filename:join(dir(), <<Id/binary, ".bin">>), term_to_binary({Meta, Rows}, [compressed])).

handle_call({start, _}, _From, #{running := R} = S) when R =/= undefined ->
    {reply, {error, busy}, S};
handle_call({start, Params}, _From, S) ->
    case {validate(Params), radmon_wind:field()} of
        {{error, _} = E, _} -> {reply, E, S};
        {_, undefined} -> {reply, {error, no_wind_forecast}, S};
        {{ok, Spec0}, #{times := _} = Field} ->
            Now = erlang:system_time(second),
            T0 = Now - Now rem 3600,
            Last = radmon_wind:last_time(Field),
            Hours = min(maps:get(hours, Spec0), (Last - T0) div 3600),
            Spec = Spec0#{t0 => T0, hours => Hours,
                          sources => [Src#{t0 => T0, hours => Hours} || Src <- maps:get(sources, Spec0)],
                          extended_from => maps:get(extended_from, Field, null)},
            Id = binary:encode_hex(crypto:strong_rand_bytes(5), lowercase),
            Meta = #{id => Id, status => running, created => Now, spec => public(Spec),
                     progress => #{phase => starting, fraction => 0.0}},
            ets:insert(?TAB, {{meta, Id}, Meta}),
            Self = self(),
            Progress = fun(Phase, Frac) -> gen_server:cast(Self, {progress, Id, Phase, Frac}) end,
            {Pid, _} = spawn_monitor(fun() -> Self ! {done, Id, catch run(Field, Spec, Progress)} end),
            logger:info("[sim] ~s started: ~s, ~.3e Bq at ~.2f, ~.2f, ~b h",
                        [Id, maps:get(id, maps:get(nuclide, Spec)), maps:get(activity_bq, Spec),
                         maps:get(lat, Spec), maps:get(lng, Spec), Hours]),
            {reply, {ok, Meta}, S#{running := {Id, Pid}}}
    end.

handle_cast({progress, Id, Phase, Frac}, S) ->
    case ets:lookup(?TAB, {meta, Id}) of
        [{_, #{status := running} = M}] ->
            ets:insert(?TAB, {{meta, Id}, M#{progress => #{phase => Phase, fraction => Frac}}});
        _ -> ok
    end,
    {noreply, S};
handle_cast(_, S) -> {noreply, S}.

handle_info({done, Id, Result}, S) ->
    [{_, Meta}] = ets:lookup(?TAB, {meta, Id}),
    Now = erlang:system_time(second),
    case Result of
        {ok, Frames, Summary} ->
            ets:insert(?TAB, [{{frame, Id, K}, Fr} || {K, Fr} <- lists:enumerate(0, Frames)]),
            ets:insert(?TAB, {{particles, Id}, playback_json(Frames)}),
            ets:insert(?TAB, {{meta, Id}, maps:merge(maps:remove(progress, Meta), Summary#{status => done, done_at => Now})}),
            _ = save(Id),
            logger:info("[sim] ~s done in ~b s", [Id, Now - maps:get(created, Meta)]);
        Other ->
            logger:warning("[sim] ~s failed: ~p", [Id, Other]),
            ets:insert(?TAB, {{meta, Id}, Meta#{status => failed, done_at => Now,
                                               error => iolist_to_binary(io_lib:format("~0p", [Other]))}})
    end,
    evict(),
    {noreply, S#{running := undefined}};
handle_info({'DOWN', _, process, Pid, Why}, #{running := {Id, Pid}} = S) when Why =/= normal ->
    handle_info({done, Id, {crashed, Why}}, S);
handle_info(_, S) -> {noreply, S}.

evict() ->
    Old = lists:nthtail(min(?KEEP, length(list())), list()),
    [begin
         ets:delete(?TAB, {meta, I}),
         ets:delete(?TAB, {particles, I}),
         file:delete(filename:join(dir(), <<I/binary, ".bin">>)),
         ets:match_delete(?TAB, {{frame, I, '_'}, '_'})
     end || #{id := I} <- Old],
    ok.

-define(PLAYBACK_PARTICLES, 1000).

playback_json(Frames) ->
    iolist_to_binary(json:encode(#{
        t => [T || #{t := T} <- Frames],
        frames => [begin
                       Ps = maps:get(particles, Fr, []),
                       Step = max(1, (length(Ps) + ?PLAYBACK_PARTICLES - 1) div ?PLAYBACK_PARTICLES),
                       lists:append([[round(La * 100) / 100, round(Lo * 100) / 100, In]
                                     || {I, {La, Lo, In}} <- lists:enumerate(Ps), (I - 1) rem Step =:= 0])
                   end || Fr <- Frames]})).

public(Spec) ->
    Pub = fun(S) ->
        (maps:with([lat, lng, activity_bq, height_m], S))#{
            nuclide => maps:with([id, name], maps:get(nuclide, S)),
            release_hours => maps:get(release_s, S) / 3600, start_hours => maps:get(start_s, S, 0) / 3600}
    end,
    Srcs = maps:get(sources, Spec, [Spec]),
    Nus = lists:usort([maps:get(id, maps:get(nuclide, S)) || S <- Srcs]),
    (maps:without([nuclide, sources], Spec))#{
        nuclide => case Nus of
                       [_] -> maps:with([id, name], maps:get(nuclide, Spec));
                       _ -> #{id => <<"mixed">>, name => iolist_to_binary(["mixed (", lists:join(", ", Nus), ")"])}
                   end,
        release_hours => maps:get(release_s, Spec) / 3600,
        sources => [Pub(S) || S <- Srcs]}.

%% ── The run ───────────────────────────────────────────────────────────────

%% On eSE, on a node of its own (radmon_sim_node): any number of sources. If that node can't be
%% started, a single source runs as PQCF tasks on this node instead.
run(Field, #{sources := Srcs}, Progress) ->
    try radmon_sim_node:run(Field, radmon_terrain:grid(), Srcs, #{}, Progress) of
        {Frames, Info} ->
            logger:info("[sim] on eSE: ~b sources, ~b entities on ~b partitions, ~.1f s",
                        [length(Srcs), maps:get(entities, Info), maps:get(partitions, Info), maps:get(seconds, Info)]),
            {ok, Frames, (summary(Frames))#{engine => maps:merge(#{name => <<"eSE">>}, maps:with([entities, partitions, particles_per_entity, seconds], Info))}}
    catch C:E when length(Srcs) =:= 1 ->
        logger:warning("[sim] eSE node failed (~p:~p), running as PQCF tasks", [C, E]),
        run_tasks(Field, hd(Srcs))
    end.

run_tasks(Field, Spec) ->
    Members = lists:enumerate(radmon_dispersion:ensemble()),
    PerMember = ?BATCHES * ?PARTICLES_PER_BATCH,
    Tasks = [{pq_task, radmon_sim_task,
              {Field, Spec, Mem, {Mi, B, erlang:phash2(maps:get(t0, Spec))},
               ?PARTICLES_PER_BATCH, PerMember}}
             || {Mi, Mem} <- Members, B <- lists:seq(1, ?BATCHES)],
    Results = pq_rexec:map(Tasks, application:get_env(radmon, plume_exec, local),
                           #{task_timeout => 1_800_000}),
    Frames = merge(Results, length(Members), maps:get(nuclide, Spec), maps:get(activity_bq, Spec) / 1.0e15),
    {ok, Frames, (summary(Frames))#{engine => #{name => <<"PQCF tasks">>}}}.

%% Ensemble mean per frame: the tasks' cell values summed, over the number of members.
%% A task's air is already a concentration (Bq/m^3); its ground is the activity in the cell
%% (Bq), made Bq/m^2 here.
merge(Results, NM, Nu) -> merge(Results, NM, Nu, 1.0).

merge(Results, NM, #{dcf_air := Fa, dcf_ground := Fg}, Pbq) ->
    [begin
         Frs = [lists:nth(K, R) || R <- Results],
         Sum = fun(Key) -> lists:foldl(fun(Fr, Acc) ->
                   maps:merge_with(fun(_, A, B) -> A + B end, Acc, maps:get(Key, Fr))
               end, #{}, Frs) end,
         Air = Sum(air), Ground = Sum(ground),
         Cells = maps:fold(fun(C, _, Acc) ->
             A = maps:get(C, Air, 0.0) / NM,
             G = maps:get(C, Ground, 0.0) / NM / radmon_sim_task:cell_area(C),
             Dose = (A * Fa + G * Fg) * 3.6e9,
             case Dose >= ?MIN_CELL_USVH_PER_PBQ * Pbq orelse G >= ?MIN_CELL_BQM2_PER_PBQ * Pbq of
                 true -> {La, Lo} = radmon_sim_task:cell_center(C), [{La, Lo, Dose, A, G} | Acc];
                 false -> Acc
             end
         end, [], maps:merge(Air, Ground)),
         Pts = [{round(La * 1000) / 1000, round(Lo * 1000) / 1000, In}
                || Fr <- Frs, {La, Lo, In} <- maps:get(pts, Fr, [])],
         #{t => maps:get(t, hd(Frs)), cells => Cells, particles => Pts,
           airborne_bq => lists:sum([maps:get(airborne_bq, Fr) || Fr <- Frs]) / NM,
           left_bq => lists:sum([maps:get(left_bq, Fr, 0.0) || Fr <- Frs]) / NM,
           deposited_bq => lists:sum(maps:values(Ground)) / NM}
     end || K <- lists:seq(1, length(hd(Results)))].

summary(Frames) ->
    FrameStats = [#{t => T, max_usvh => lists:max([0.0 | [D || {_, _, D, _, _} <- Cs]]),
                    left_bq => maps:get(left_bq, Fr, 0.0),
                    max_bqm2 => lists:max([0.0 | [G || {_, _, _, _, G} <- Cs]]),
                    airborne_bq => Ab, deposited_bq => Dp, cells => length(Cs)}
                  || #{t := T, cells := Cs, airborne_bq := Ab, deposited_bq := Dp} = Fr <- Frames],
    Points = [point_series(P, Frames) || P <- radmon_points:list()],
    #{frames => FrameStats, points => Points}.

point_series(#{id := Id, name := Name, lat := La, lng := Lo}, Frames) ->
    {CLa, CLo} = radmon_sim_task:cell_center(radmon_sim_task:cell(La, Lo)),
    Series = [case [D || {A, B, D, _, _} <- Cs, A == CLa, B == CLo] of
                  [D | _] -> D;
                  [] -> 0.0
              end || #{cells := Cs} <- Frames],
    Times = [T || #{t := T} <- Frames],
    Peak = lists:max([0.0 | Series]),
    Arrival = case [T || {T, D} <- lists:zip(Times, Series), D >= ?ARRIVAL_USVH] of
                  [] -> null;
                  [T | _] -> T
              end,
    #{id => Id, name => Name, lat => La, lng => Lo, usvh => Series, peak_usvh => Peak,
      peak_t => case Peak > 0 of
                    true -> element(1, hd([TD || TD = {_, D} <- lists:zip(Times, Series), D == Peak]));
                    false -> null
                end,
      arrival_t => Arrival}.
