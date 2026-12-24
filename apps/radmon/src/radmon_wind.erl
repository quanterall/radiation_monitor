%%% The weather the simulations and the map use, from Open-Meteo (free, no key), on two grids:
%%%
%%%   europe  3°, 12–75°N × 30°W–69°E (748 points), hourly, 11 days, refreshed every 6 h
%%%   world   6°, the Northern Hemisphere 0–90°N × 180°W–174°E (960 points), hourly, 16 days,
%%%           refreshed every 12 h, continued to ~30 days by ECMWF's extended-range forecast
%%%           (EC46 ensemble mean, 6-hourly, Open-Meteo's seasonal API), fetched daily
%%%
%%% A place uses the European grid inside it, blended into the world grid over the outer 3° of
%%% the European grid, and the world grid elsewhere and after the European forecast ends; the
%%% world grid wraps around the date line. So particles can circle the hemisphere.
%%%
%%% Transport wind = mean of the 10 m and the 850 hPa wind (a boundary-layer average); where
%%% 850 hPa is missing (terrain above it), the 10 m wind alone. EC46 has no 850 hPa wind: its
%%% 10 m wind is scaled at each grid point by the ratio of the forecast's transport speed to
%%% EC46's 10 m speed over the days both cover (kept within 1-2). EC46's precipitation is its
%%% 6-hour total over 6. The field's extended_from says where EC46 takes over.
%%%
%%% Open-Meteo's free tier: 600 calls a minute, 5 000 an hour, 10 000 a day, a location a call,
%%% more than 14 days counting more. Europe ~3 000 a day, world ~2 200, EC46 ~2 100: ~7 300.
%%% Batches are paced, a 429 waits 30 min, every part is saved in the data directory and reused
%%% on start while fresh; first fetches are staggered.
%%%
%%% Kept in persistent_term: the European field with the world field under its `world` key.
%%% A field: #{format => 2, lats, lons, times (hourly, unix s), data: tuple per hour of binary
%%% (20 bytes a point: U, V, PrecipMmH, CloudPct, Temp2mC, float32, row-major lat × lon),
%%% fetched_at, extended_from}.
-module(radmon_wind).
-behaviour(gen_server).

-export([start_link/0, field/0, sample/4, grid_at/1, grid_at/2, make/4, compose/2, last_time/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(URL, "https://api.open-meteo.com/v1/forecast").
-define(EXT_URL, "https://seasonal-api.open-meteo.com/v1/seasonal").
-define(PT_KEY, {?MODULE, field}).
-define(PT_BYTES, 20).
-define(BLEND_DEG, 3.0).
-define(RETRY_MS, 10 * 60 * 1000).
-define(RATE_LIMITED_MS, 30 * 60 * 1000).
-define(EXT_DAYS, 31).

%% {Name, Lats, Lons, ForecastDays, RefreshS, Batch, SavedFile}
grid(europe) -> #{lats => [12.0 + 3.0 * I || I <- lists:seq(0, 21)], lons => [-30.0 + 3.0 * I || I <- lists:seq(0, 33)],
                  days => 11, refresh => 6 * 3600, batch => 50, file => "wind_field.bin"};
grid(world)  -> #{lats => [6.0 * I || I <- lists:seq(0, 15)], lons => [-180.0 + 6.0 * I || I <- lists:seq(0, 59)],
                  days => 16, refresh => 12 * 3600, batch => 40, file => "wind_world.bin"};
grid(ext)    -> #{lats => maps:get(lats, grid(world)), lons => maps:get(lons, grid(world)),
                  days => ?EXT_DAYS, refresh => 24 * 3600, batch => 20, file => "wind_world_ext.bin"}.

-define(BATCH_GAP_MS, 7000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

field() -> persistent_term:get(?PT_KEY, undefined).

%% The last hour any part of the field covers.
last_time(#{times := Ts} = F) ->
    Own = element(tuple_size(Ts), Ts),
    case F of
        #{world := #{times := WTs}} -> max(Own, element(tuple_size(WTs), WTs));
        _ -> Own
    end.

%% {U, V, Precip, Cloud, Temp} at a place and time.
sample(#{world := W} = E, Lat, Lng, T) ->
    Lng1 = wrap(Lng),
    WE = europe_weight(E, Lat, Lng1, T),
    if WE >= 1.0 -> sample_grid(E, Lat, Lng1, T);
       WE =< 0.0 -> sample_world(W, Lat, Lng1, T);
       true -> lerp(sample_world(W, Lat, Lng1, T), sample_grid(E, Lat, Lng1, T), WE)
    end;
sample(F, Lat, Lng, T) -> sample_grid(F, Lat, Lng, T).

%% How much of the European grid a place gets: 1 inside, 0 outside or after its last hour,
%% rising across its outer ?BLEND_DEG.
europe_weight(#{lats := Lats, lons := Lons, times := Ts}, Lat, Lng, T) ->
    case T > element(tuple_size(Ts), Ts) of
        true -> 0.0;
        false ->
            D = lists:min([Lat - element(1, Lats), element(tuple_size(Lats), Lats) - Lat,
                           Lng - element(1, Lons), element(tuple_size(Lons), Lons) - Lng]),
            max(0.0, min(1.0, D / ?BLEND_DEG))
    end.

wrap(L) when L >= 180.0 -> wrap(L - 360.0);
wrap(L) when L < -180.0 -> wrap(L + 360.0);
wrap(L) -> L.

%% Bilinear in space, linear in time, clamped to the grid and to the forecast window.
sample_grid(#{lats := Lats, lons := Lons, times := Ts, data := D}, Lat, Lng, T) ->
    {I0, I1, Fi} = reg(element(1, Lats), element(2, Lats) - element(1, Lats), tuple_size(Lats), Lat),
    {J0, J1, Fj} = reg(element(1, Lons), element(2, Lons) - element(1, Lons), tuple_size(Lons), Lng),
    at_time(D, Ts, T, tuple_size(Lons), {I0, I1, Fi}, {J0, J1, Fj}).

%% The world grid: periodic in longitude.
sample_world(#{lats := Lats, lons := Lons, times := Ts, data := D}, Lat, Lng, T) ->
    {I0, I1, Fi} = reg(element(1, Lats), element(2, Lats) - element(1, Lats), tuple_size(Lats), Lat),
    NL = tuple_size(Lons), Step = element(2, Lons) - element(1, Lons),
    X = (Lng - element(1, Lons)) / Step,
    J = floor(X),
    J0 = (J rem NL + NL) rem NL + 1, J1 = J0 rem NL + 1,
    at_time(D, Ts, T, NL, {I0, I1, Fi}, {J0, J1, X - J}).

at_time(D, Ts, T, NL, {I0, I1, Fi}, {J0, J1, Fj}) ->
    {K0, K1, Fk} = reg(element(1, Ts), 3600, tuple_size(Ts), T),
    Sp = fun(K) ->
        Row = element(K, D),
        lerp(lerp(pt(Row, I0, J0, NL), pt(Row, I0, J1, NL), Fj),
             lerp(pt(Row, I1, J0, NL), pt(Row, I1, J1, NL), Fj), Fi)
    end,
    case K0 =:= K1 of
        true  -> Sp(K0);
        false -> lerp(Sp(K0), Sp(K1), Fk)
    end.

%% Index pair (1-based) and fraction on a regular axis starting at X0, clamped.
reg(X0, Step, N, X) ->
    F = (X - X0) / Step,
    if F =< 0 -> {1, 1, 0.0};
       F >= N - 1 -> {N, N, 0.0};
       true -> I = trunc(F), {I + 1, I + 2, F - I}
    end.

pt(Row, I, J, NL) ->
    Off = ((I - 1) * NL + J - 1) * ?PT_BYTES,
    <<_:Off/binary, U:32/float, V:32/float, P:32/float, C:32/float, Tc:32/float, _/binary>> = Row,
    {U, V, P, C, Tc}.

%% A field from its axes and, per hour, the points' {U, V, P, C, T} in row-major order.
make(Lats, Lons, Times, RowFun) ->
    Data = list_to_tuple([<< <<U:32/float, V:32/float, P:32/float, C:32/float, Tc:32/float>>
                             || {U, V, P, C, Tc} <- RowFun(K) >>
                          || K <- lists:seq(1, length(Times))]),
    #{format => 2, lats => list_to_tuple(Lats), lons => list_to_tuple(Lons),
      times => list_to_tuple(Times), data => Data, fetched_at => erlang:system_time(second)}.

%% A grid at the forecast hour nearest to T, for the map: europe, or world.
grid_at(T) -> grid_at(T, europe).
grid_at(T, Which) ->
    case {field(), Which} of
        {undefined, _} -> undefined;
        {#{world := W}, world} -> grid_points(W, T);
        {_, world} -> undefined;
        {F, _} -> grid_points(F, T)
    end.

grid_points(#{lats := Lats, lons := Lons, times := Ts, data := D, fetched_at := F}, T) ->
    {K0, K1, Fk} = reg(element(1, Ts), 3600, tuple_size(Ts), T),
    K = case Fk >= 0.5 of true -> K1; false -> K0 end,
    Row = element(K, D),
    NL = tuple_size(Lons),
    Pts = [begin
               {U, V, P, C, Tc} = pt(Row, I, J, NL),
               #{lat => element(I, Lats), lng => element(J, Lons),
                 u => r2(U), v => r2(V), precip => r2(P), cloud => round(C), temp => r2(Tc)}
           end || I <- lists:seq(1, tuple_size(Lats)), J <- lists:seq(1, NL)],
    #{time => element(K, Ts), times => tuple_to_list(Ts), fetched_at => F,
      rows => tuple_size(Lats), cols => NL, points => Pts}.

%% ── gen_server ────────────────────────────────────────────────────────────

init([]) ->
    Now = erlang:system_time(second),
    %% each part: the saved one while fresh, else fetched (first fetches staggered)
    S = maps:from_list([{Part, case load(Part) of
                                   {ok, #{fetched_at := At} = V} ->
                                       schedule(Part, max(0, maps:get(refresh, grid(Part)) - (Now - At)) * 1000),
                                       V;
                                   none -> schedule(Part, Delay), undefined
                               end}
                        || {Part, Delay} <- [{europe, 0}, {world, 240_000}, {ext, 480_000}]]),
    publish(S),
    {ok, S}.

schedule(Part, Ms) -> erlang:send_after(Ms, self(), {refresh, Part}).

file(Part) -> filename:join(radmon_config:data_dir(), maps:get(file, grid(Part))).

load(Part) ->
    try
        {ok, Bin} = file:read_file(file(Part)),
        #{format := 2, fetched_at := At} = T = binary_to_term(Bin, [safe]),
        Fresh = erlang:system_time(second) - At < maps:get(refresh, grid(Part)),
        Shape = Part =:= ext orelse tuple_size(maps:get(lats, T)) =:= length(maps:get(lats, grid(Part))),
        case Fresh andalso Shape of
            true  -> {ok, T};
            false -> none
        end
    catch _:_ -> none
    end.

%% The field everyone reads: Europe, with the world (continued by EC46) under `world`.
publish(#{europe := undefined}) -> ok;
publish(#{europe := E, world := W, ext := Ext}) ->
    Field = case {W, Ext} of
                {undefined, undefined} -> E#{extended_from => null};
                %% no hemisphere forecast yet (rate limit, first start): EC46 alone meanwhile
                {undefined, _} -> World = ext_only(Ext),
                                  E#{world => World, extended_from => maps:get(extended_from, World)};
                _ -> World = compose(W, Ext),
                     E#{world => World, extended_from => maps:get(extended_from, World)}
            end,
    persistent_term:put(?PT_KEY, Field),
    radmon_plume:wind_updated(),
    ok.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info({refresh, Part}, S) ->
    Self = self(),
    spawn_link(fun() -> Self ! {fetched, Part, safe(fun() -> fetch(Part) end)} end),
    {noreply, S};
handle_info({fetched, Part, {ok, V}}, S) ->
    _ = file:write_file(file(Part), term_to_binary(V, [compressed])),
    S1 = S#{Part := V},
    publish(S1),
    logger:info("[wind] ~s updated: ~s", [Part, describe(V)]),
    schedule(Part, maps:get(refresh, grid(Part)) * 1000),
    {noreply, S1};
handle_info({fetched, Part, {error, {http, 429}}}, S) ->
    logger:warning("[wind] ~s: Open-Meteo rate limit reached, next try in 30 min", [Part]),
    schedule(Part, ?RATE_LIMITED_MS),
    {noreply, S};
handle_info({fetched, Part, {error, Why}}, S) ->
    logger:warning("[wind] ~s fetch failed, keeping the previous one: ~p", [Part, Why]),
    schedule(Part, ?RETRY_MS),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

describe(#{times := Ts, lats := La, lons := Lo}) when is_tuple(Ts) ->
    io_lib:format("~b points x ~b hours", [tuple_size(La) * tuple_size(Lo), tuple_size(Ts)]);
describe(#{times := Ts}) -> io_lib:format("~b steps of 6 h", [length(Ts)]).

safe(F) -> try F() catch C:E -> {error, {C, E}} end.

%% ── Fetch ─────────────────────────────────────────────────────────────────

fetch(Part) ->
    #{lats := Lats, lons := Lons, batch := N} = grid(Part),
    Coords = [{La, Lo} || La <- Lats, Lo <- Lons],
    {Fetch, Done} = case Part of
                        ext -> {fun fetch_ext_batch/1, fun build_ext/1};
                        _ -> {fun(B) -> fetch_batch(B, maps:get(days, grid(Part))) end,
                              fun(Series) -> build(Series, Lats, Lons) end}
                    end,
    batches(chunks(Coords, N), [], Fetch, Done).

%% Batch after batch, paced; the first failure ends the fetch (a partial field would be wrong,
%% the old one is kept).
batches([], Acc, _Fetch, Done) -> Done(lists:append(lists:reverse(Acc)));
batches([B | Rest], Acc, Fetch, Done) ->
    case retry(fun() -> Fetch(B) end, 3) of
        {ok, L} ->
            Rest =/= [] andalso timer:sleep(?BATCH_GAP_MS),
            batches(Rest, [L | Acc], Fetch, Done);
        {error, _} = E -> E
    end.

%% Open-Meteo answers an occasional 503 under load; a 429 is not retried here.
retry(F, N) ->
    case F() of
        {ok, _} = Ok -> Ok;
        {error, {http, 429}} = E -> E;
        {error, _} = E when N =< 1 -> E;
        {error, _} -> timer:sleep(5000), retry(F, N - 1)
    end.

coords_query(Coords) ->
    Join = fun(L) -> lists:join(",", [float_to_list(X, [{decimals, 1}]) || X <- L]) end,
    ["?latitude=", Join([La || {La, _} <- Coords]), "&longitude=", Join([Lo || {_, Lo} <- Coords])].

fetch_batch(Coords, Days) ->
    Url = lists:flatten([?URL, coords_query(Coords),
        "&hourly=wind_speed_10m,wind_direction_10m,wind_speed_850hPa,wind_direction_850hPa,"
        "precipitation,cloud_cover,temperature_2m",
        "&wind_speed_unit=ms&timeformat=unixtime&timezone=GMT&forecast_days=", integer_to_list(Days)]),
    case radmon_http:get_json(Url, 90_000) of
        {ok, L} when is_list(L), length(L) =:= length(Coords) -> {ok, [hourly(P) || P <- L]};
        {ok, #{<<"hourly">> := _} = One} when length(Coords) =:= 1 -> {ok, [hourly(One)]};
        {ok, #{<<"reason">> := R}} -> {error, R};
        {ok, _} -> {error, unexpected_format};
        Err -> Err
    end.

%% One point's series: {Times, [{U, V, P, C, T}]}
hourly(#{<<"hourly">> := H}) ->
    G = fun(K) -> maps:get(K, H, []) end,
    Rows = lists:zipwith3(fun(S10, D10, {S85, D85, {P, C, Tc}}) ->
        {U, V} = transport(S10, D10, S85, D85),
        {U, V, num(P), num(C), num(Tc)}
    end, G(<<"wind_speed_10m">>), G(<<"wind_direction_10m">>),
        lists:zip3(G(<<"wind_speed_850hPa">>), G(<<"wind_direction_850hPa">>),
                   lists:zip3(G(<<"precipitation">>), G(<<"cloud_cover">>), G(<<"temperature_2m">>)))),
    {G(<<"time">>), Rows}.

transport(S10, D10, S85, D85) ->
    W10 = uv(S10, D10),
    case uv(S85, D85) of
        undefined -> default0(W10);
        {U85, V85} ->
            case W10 of
                undefined  -> {U85, V85};
                {U10, V10} -> {(U10 + U85) / 2, (V10 + V85) / 2}
            end
    end.

uv(S, D) when is_number(S), is_number(D) -> radmon_geo:uv(float(S), float(D));
uv(_, _) -> undefined.

default0(undefined) -> {0.0, 0.0};
default0(W) -> W.

build([{Ts, _} | _] = Series, Lats, Lons) ->
    NT = length(Ts),
    Regular = Ts =:= [hd(Ts) + 3600 * I || I <- lists:seq(0, NT - 1)],
    case Regular andalso lists:all(fun({T, R}) -> T =:= Ts andalso length(R) =:= NT end, Series) of
        false -> {error, ragged_series};
        true ->
            Cols = [list_to_tuple(R) || {_, R} <- Series],
            {ok, make(Lats, Lons, Ts, fun(K) -> [element(K, C) || C <- Cols] end)}
    end.

%% ── EC46 extended range ───────────────────────────────────────────────────

fetch_ext_batch(Coords) ->
    Url = lists:flatten([?EXT_URL, coords_query(Coords),
        "&models=ecmwf_ec46_ensemble_mean",
        "&hourly=wind_u_component_10m,wind_v_component_10m,precipitation,cloud_cover,temperature_2m",
        "&wind_speed_unit=ms&timeformat=unixtime&timezone=GMT&forecast_days=", integer_to_list(?EXT_DAYS)]),
    case radmon_http:get_json(Url, 90_000) of
        {ok, L} when is_list(L), length(L) =:= length(Coords) -> {ok, [ext_series(P) || P <- L]};
        {ok, #{<<"hourly">> := _} = One} when length(Coords) =:= 1 -> {ok, [ext_series(One)]};
        {ok, #{<<"reason">> := R}} -> {error, R};
        {ok, _} -> {error, unexpected_format};
        Err -> Err
    end.

%% One point: {Times, [{U, V, P mm/h, C, T}]}; a missing value is 0 (rare, at the run's start).
ext_series(#{<<"hourly">> := H}) ->
    G = fun(K) -> maps:get(K, H, []) end,
    Rows = [{num(U), num(V), num(P) / 6, num(C), num(T)}
            || {U, V, {P, C, T}} <- lists:zip3(G(<<"wind_u_component_10m">>), G(<<"wind_v_component_10m">>),
                                              lists:zip3(G(<<"precipitation">>), G(<<"cloud_cover">>),
                                                         G(<<"temperature_2m">>)))],
    {G(<<"time">>), Rows}.

build_ext([{Ts, _} | _] = Series) ->
    case lists:all(fun({T, R}) -> T =:= Ts andalso length(R) =:= length(Ts) end, Series) of
        false -> {error, ragged_series};
        true -> {ok, #{format => 2, times => Ts, cols => list_to_tuple([list_to_tuple(R) || {_, R} <- Series]),
                       fetched_at => erlang:system_time(second)}}
    end.

%% A forecast continued by EC46 (on the same grid): from the hour after the forecast ends, hourly.
compose(Fc, undefined) -> Fc#{extended_from => null};
compose(#{lats := Lats, lons := Lons, times := FTs, data := FD} = Fc, #{times := ETs, cols := Cols}) ->
    NL = tuple_size(Lons), NP = tuple_size(Lats) * NL,
    F0 = element(1, FTs), FLast = element(tuple_size(FTs), FTs),
    ETup = list_to_tuple(ETs), NE = tuple_size(ETup),
    case NE >= 2 andalso tuple_size(Cols) =:= NP andalso element(NE, ETup) > FLast of
        false -> Fc#{extended_from => null};
        true ->
            %% per point: the forecast's transport speed over EC46's 10 m speed, on the overlap
            Overlap = [{K, (T - F0) div 3600 + 1} || {K, T} <- lists:enumerate(ETs), T >= F0, T =< FLast],
            Factor = list_to_tuple([begin
                I = (P - 1) div NL + 1, J = (P - 1) rem NL + 1, Col = element(P, Cols),
                {SF, SE} = lists:foldl(fun({K, H}, {A, B}) ->
                    {U, V, _, _, _} = pt(element(H, FD), I, J, NL),
                    {Ue, Ve, _, _, _} = element(K, Col),
                    {A + math:sqrt(U * U + V * V), B + math:sqrt(Ue * Ue + Ve * Ve)}
                end, {0.0, 0.0}, Overlap),
                case SE > 1.0 of true -> max(1.0, min(2.0, SF / SE)); false -> 1.3 end
            end || P <- lists:seq(1, NP)]),
            Hours = lists:seq(FLast + 3600, min(element(NE, ETup), F0 + ?EXT_DAYS * 86400), 3600),
            Rows = [ext_row(T, ETup, Cols, Factor, NP) || T <- Hours],
            Fc#{times := list_to_tuple(tuple_to_list(FTs) ++ Hours),
                data := list_to_tuple(tuple_to_list(FD) ++ Rows),
                extended_from => FLast + 3600}
    end.

%% The hemisphere from EC46 alone, hourly from its first step: its 10 m wind times 1.3 for the
%% transport wind (no forecast to scale it against yet). Marked as extended range throughout.
ext_only(#{times := ETs, cols := Cols}) ->
    #{lats := Lats, lons := Lons} = grid(ext),
    ETup = list_to_tuple(ETs), NP = tuple_size(Cols),
    Hours = lists:seq(hd(ETs), lists:last(ETs), 3600),
    Factor = list_to_tuple(lists:duplicate(NP, 1.3)),
    #{format => 2, lats => list_to_tuple(Lats), lons => list_to_tuple(Lons), times => list_to_tuple(Hours),
      data => list_to_tuple([ext_row(T, ETup, Cols, Factor, NP) || T <- Hours]),
      fetched_at => erlang:system_time(second), extended_from => hd(Hours)}.

ext_row(T, ETup, Cols, Factor, NP) ->
    {K0, K1, F} = reg(element(1, ETup), element(2, ETup) - element(1, ETup), tuple_size(ETup), T),
    << <<(U * Fa):32/float, (V * Fa):32/float, Pr:32/float, C:32/float, Tc:32/float>>
       || P <- lists:seq(1, NP),
          Fa <- [element(P, Factor)],
          {U, V, Pr, C, Tc} <- [lerp(element(K0, element(P, Cols)), element(K1, element(P, Cols)), F)] >>.

%% ── Helpers ───────────────────────────────────────────────────────────────

lerp({A1, B1, C1, D1, E1}, {A2, B2, C2, D2, E2}, F) ->
    G = 1.0 - F,
    {A1 * G + A2 * F, B1 * G + B2 * F, C1 * G + C2 * F, D1 * G + D2 * F, E1 * G + E2 * F}.

num(X) when is_number(X) -> float(X);
num(_) -> 0.0.

chunks([], _) -> [];
chunks(L, N) when length(L) =< N -> [L];
chunks(L, N) -> {H, T} = lists:split(N, L), [H | chunks(T, N)].

r2(X) -> round(X * 100) / 100.
