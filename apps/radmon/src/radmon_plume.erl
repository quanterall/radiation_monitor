%%% Puff tracks from every plume-source station, for every ensemble member, recomputed when
%%% stations or the wind forecast change (debounced). A source is assumed to keep emitting,
%%% its excess fading with τ_source: one puff per hour from now to the horizon.
%%%
%%% Stored in ETS by hour, so a receptor reads only what it needs:
%%%   {meta, #{version, t0, horizon, sources}}
%%%   {{Version, Member, Hour}, [{SourceIndex, Lat, Lng, SigmaY_m, Amplitude µSv/h}]}
%%% The points (eSE entities) pick a new run up on their next clock step.
%%%
%%% Also owns radmon_forecasts, which the points write and the web layer reads.
-module(radmon_plume).
-behaviour(gen_server).

-export([start_link/0, stations_updated/0, wind_updated/0, meta/0, puffs/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, radmon_plume).
-define(DEBOUNCE_MS, 5000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

stations_updated() -> gen_server:cast(?MODULE, changed).
wind_updated()     -> gen_server:cast(?MODULE, changed).

meta() ->
    case ets:lookup(?TAB, meta) of
        [{_, M}] -> M;
        []       -> undefined
    end.

puffs(Version, Member, Hour) ->
    case ets:lookup(?TAB, {Version, Member, Hour}) of
        [{_, L}] -> L;
        []       -> []
    end.

%% ── gen_server ────────────────────────────────────────────────────────────

init([]) ->
    ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]),
    ets:new(radmon_forecasts, [named_table, public, set, {read_concurrency, true}]),
    {ok, #{timer => undefined, running => false, dirty => false, version => 0}}.

handle_call(_, _, S) -> {reply, ok, S}.

handle_cast(changed, #{timer := undefined} = S) ->
    {noreply, S#{timer := erlang:send_after(?DEBOUNCE_MS, self(), recompute)}};
handle_cast(changed, S) ->
    {noreply, S}.

handle_info(recompute, #{running := true} = S) ->
    {noreply, S#{timer := undefined, dirty := true}};
handle_info(recompute, #{version := V} = S) ->
    Self = self(),
    V1 = V + 1,
    spawn_link(fun() -> Self ! {computed, V1, compute()} end),
    {noreply, S#{timer := undefined, running := true, version := V1}};
handle_info({computed, V, {Meta, Rows}}, #{dirty := Dirty} = S) ->
    ets:insert(?TAB, [{{V, M, H}, L} || {{M, H}, L} <- maps:to_list(Rows)]),
    ets:insert(?TAB, {meta, Meta#{version => V}}),
    ets:select_delete(?TAB, [{{{'$1', '_', '_'}, '_'}, [{'<', '$1', V}], [true]}]),
    logger:info("[plume] v~b: ~b source station(s), ~b h horizon",
                [V, length(maps:get(sources, Meta)), maps:get(horizon, Meta)]),
    Dirty andalso gen_server:cast(self(), changed),
    {noreply, S#{running := false, dirty := false}};
handle_info(_, S) -> {noreply, S}.

%% ── Computation ───────────────────────────────────────────────────────────

compute() ->
    Now = erlang:system_time(second),
    T0 = Now - Now rem 3600,
    case radmon_wind:field() of
        undefined ->
            {#{t0 => T0, horizon => 0, sources => [], wind => false}, #{}};
        #{times := Ts} = Field ->
            Last = element(tuple_size(Ts), Ts),
            H = max(0, min(radmon_config:model(horizon_h), (Last - T0) div 3600)),
            Sources = radmon_stations:plume_sources(),
            Opts = #{sigma_y0 => radmon_config:model(puff_sigma_y0_m),
                     sigma_z0 => radmon_config:model(puff_sigma_z0_m),
                     depletion_tau_h => radmon_config:model(depletion_tau_h)},
            TauSrc = radmon_config:model(source_tau_h),
            Members = lists:enumerate(radmon_dispersion:ensemble()),
            %% One PQCF task per (member, source): pure data in, puff samples out, so the
            %% result is the same on this node or spread over others (plume_exec).
            Tasks = [{pq_task, radmon_plume_task, {Field, Mem, Src, T0, H, TauSrc, Opts}}
                     || {_, Mem} <- Members, Src <- lists:enumerate(Sources)],
            Results = pq_rexec:map(Tasks, application:get_env(radmon, plume_exec, local), #{}),
            Empty = maps:from_list([{{Mi, Hr}, []} || {Mi, _} <- Members, Hr <- lists:seq(0, H)]),
            Keys = [Mi || {Mi, _} <- Members, _ <- Sources],
            Rows = lists:foldl(fun({Mi, Samples}, Acc) ->
                lists:foldl(fun({Hr, P}, A) ->
                    maps:update_with({Mi, Hr}, fun(L) -> [P | L] end, A)
                end, Acc, Samples)
            end, Empty, lists:zip(Keys, Results)),
            Src = [maps:with([id, name, source, lat, lng, usv_h, baseline, excess], St)
                   || St <- Sources],
            {#{t0 => T0, horizon => H, sources => Src, wind => true,
               members => length(Members)}, Rows}
    end.
