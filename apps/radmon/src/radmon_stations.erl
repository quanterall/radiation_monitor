%%% Station ingestion: polls every source on its own interval, keeps each station's latest
%%% reading and its history, and derives its baseline and its excess above it.
%%%
%%% Baseline = median of the station's history older than 2 h (the current event excluded),
%%%            once it has at least 6 such values.
%%% Noise    = max(0.02, 3 × 1.4826 × MAD) µSv/h.
%%% Excess   = latest − baseline, kept when ≥ max(noise, 25 % of baseline, 0.03 µSv/h).
%%%
%%% A station with an excess is a plume source when it is official (quality ≥ 0.9) or
%%% another station with an excess lies within 50 km (a single citizen sensor spiking is
%%% far more often a faulty sensor than a plume).
%%%
%%% Citizen readings (quality < 0.9) outside 0.02–5 µSv/h are dropped as implausible: on
%%% 2026-12-24 about 5 % of Radmon stations reported 17–4 200 µSv/h (misconfigured CPM
%%% conversion) while official stations nearby read ~0.1. A real release of that size would
%%% show on official networks too.
%%%
%%% Levels by absolute dose rate (µSv/h), as in Osiris:
%%%   none ≤ 0.30 < low ≤ 0.50 < elevated ≤ 1.0 < high ≤ 10 < critical
-module(radmon_stations).
-behaviour(gen_server).

-export([start_link/0, all/0, get/1, plume_sources/0, status/0, level/1, sources/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, radmon_stations).
-define(HIST, radmon_station_hist).
-define(HIST_MAX, 96).
-define(BASELINE_GAP_S, 7200).
-define(BASELINE_MIN_N, 6).
-define(STALE_S, 6 * 3600).
-define(CORROBORATE_KM, 50.0).

%% radmon_src_safecast (the measurements API) is not polled: it has nothing newer than 2017 in
%% Europe (checked 2026-12-24); Safecast's real-time sensors are radmon_src_safecast_rt.
sources() -> [radmon_src_bfs, radmon_src_teleray, radmon_src_stuk, radmon_src_safecast_rt,
              radmon_src_radmon].

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

all() -> [S || {_, S} <- ets:tab2list(?TAB)].

get(Id) ->
    case ets:lookup(?TAB, Id) of
        [{_, S}] -> {ok, S};
        []       -> not_found
    end.

status() -> gen_server:call(?MODULE, status).

%% Stations whose excess is treated as the near-ground signature of an airborne release.
plume_sources() ->
    Elevated = [S || S = #{excess := E} <- all(), E > 0.0],
    [S || S = #{quality := Q} <- Elevated, Q >= 0.9 orelse corroborated(S, Elevated)].

corroborated(#{id := Id, lat := La, lng := Lo}, Elevated) ->
    lists:any(fun(#{id := I2, lat := La2, lng := Lo2}) ->
        I2 =/= Id andalso radmon_geo:distance_km(La, Lo, La2, Lo2) =< ?CORROBORATE_KM
    end, Elevated).

level(U) when U > 10.0 -> critical;
level(U) when U > 1.0  -> high;
level(U) when U > 0.5  -> elevated;
level(U) when U > 0.3  -> low;
level(_)               -> none.

%% ── gen_server ────────────────────────────────────────────────────────────

init([]) ->
    ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]),
    %% History survives restarts, so baselines need no new warm-up.
    {ok, _} = dets:open_file(?HIST, [{file, filename:join(radmon_config:data_dir(), "station_hist.dets")},
                                     {type, set}]),
    [self() ! {poll, M} || M <- sources()],
    process_flag(trap_exit, true),
    {ok, #{status => #{}, polling => #{}}}.

handle_call(status, _From, #{status := St} = S) ->
    {reply, St, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({poll, M}, #{polling := P} = S) ->
    erlang:send_after(M:interval_s() * 1000, self(), {poll, M}),
    case maps:is_key(M, P) of
        true -> {noreply, S};       %% the previous fetch is still running
        false ->
            Self = self(),
            {Pid, Ref} = spawn_monitor(fun() -> Self ! {fetched, M, safe_fetch(M)} end),
            {noreply, S#{polling := P#{M => {Pid, Ref}}}}
    end;
handle_info({fetched, M, Result}, #{status := St, polling := P} = S) ->
    {{_, Ref}, P1} = maps:take(M, P),
    erlang:demonitor(Ref, [flush]),
    Now = erlang:system_time(second),
    Entry = case Result of
        {ok, Rs} ->
            InRegion = [R || R = #{lat := La, lng := Lo} <- Rs, radmon_config:in_region(La, Lo)],
            {Good, Bad} = lists:partition(fun plausible/1, InRegion),
            lists:foreach(fun(R) -> ingest(R, Now) end, Good),
            logger:info("[stations] ~s: ~b readings in region, ~b implausible dropped",
                        [M:name(), length(Good), length(Bad)]),
            #{ok_at => Now, count => length(Good), dropped => length(Bad), error => null};
        {error, Why} ->
            logger:warning("[stations] ~s failed: ~p", [M:name(), Why]),
            maps:merge(#{ok_at => null, count => 0},
                       (maps:get(M:name(), St, #{}))#{error => iolist_to_binary(io_lib:format("~p", [Why]))})
    end,
    sweep(Now),
    radmon_plume:stations_updated(),
    {noreply, S#{status := St#{M:name() => Entry}, polling := P1}};
handle_info({'DOWN', Ref, process, _, Why}, #{polling := P} = S) ->
    P1 = maps:filter(fun(M, {_, R}) when R =:= Ref ->
                             logger:warning("[stations] ~p fetch crashed: ~p", [M, Why]), false;
                        (_, _) -> true
                     end, P),
    {noreply, S#{polling := P1}};
handle_info(_, S) -> {noreply, S}.

terminate(_, _) -> dets:close(?HIST).

plausible(#{quality := Q}) when Q >= 0.9 -> true;
plausible(#{usv_h := U}) -> U >= 0.02 andalso U =< 5.0.

safe_fetch(M) ->
    try M:fetch()
    catch C:E -> {error, {C, E}}
    end.

%% ── Per-station state ─────────────────────────────────────────────────────

ingest(#{id := Id, usv_h := V, ts := Ts} = R, Now) when is_float(V) ->
    H0 = case dets:lookup(?HIST, Id) of [{_, Prev}] -> Prev; _ -> [] end,
    H = case H0 of
            [{Ts, _} | _]  -> H0;                       %% same measurement polled again
            _              -> lists:sublist([{Ts, V} | H0], ?HIST_MAX)
        end,
    ok = dets:insert(?HIST, {Id, H}),
    Older = [X || {T, X} <- H, T < Ts - ?BASELINE_GAP_S],
    {Baseline, Noise} = case length(Older) >= ?BASELINE_MIN_N of
        true ->
            Med = median(Older),
            Mad = median([abs(X - Med) || X <- Older]),
            {Med, max(0.02, 3 * 1.4826 * Mad)};
        false -> {null, null}
    end,
    Excess = case Baseline of
        null -> 0.0;
        _ ->
            D = V - Baseline,
            case D >= lists:max([Noise, 0.25 * Baseline, 0.03]) of
                true  -> D;
                false -> 0.0
            end
    end,
    ets:insert(?TAB, {Id, R#{baseline => Baseline, noise => Noise, excess => Excess,
                             level => level(V), n_hist => length(H), seen => Now}});
ingest(_, _) -> ok.

sweep(Now) ->
    Stale = [Id || {Id, #{seen := Seen}} <- ets:tab2list(?TAB), Now - Seen > ?STALE_S],
    [ets:delete(?TAB, Id) || Id <- Stale],
    ok.

median(L) ->
    S = lists:sort(L),
    N = length(S),
    case N rem 2 of
        1 -> lists:nth(N div 2 + 1, S);
        0 -> (lists:nth(N div 2, S) + lists:nth(N div 2 + 1, S)) / 2
    end.
