%%% Hourly wind, precipitation and temperature forecast over Europe, the Mediterranean and the
%%% nearest parts of Africa and Asia, from Open-Meteo (free, no key), on a 3° grid:
%%% 22 latitudes (12–75°N) × 34 longitudes (30°W–69°E) = 748 points, 11 days (264 h) ahead,
%%% refreshed every 3 h (≈6 000 calls a day, under the free tier's 10 000). The 48 h prediction
%%% uses the first two days; release simulations use up to ten.
%%%
%%% Transport wind = mean of the 10 m and the 850 hPa wind (a boundary-layer average);
%%% where 850 hPa is missing (terrain above it), the 10 m wind alone.
%%%
%%% Beyond the 11 days, up to ~30, the field continues with ECMWF's extended-range forecast
%%% (EC46, ensemble mean, 6-hourly, Open-Meteo's seasonal API), interpolated to hourly so the
%%% field stays regular. EC46 has no 850 hPa wind: its 10 m wind is scaled at each grid point
%%% by the ratio of the forecast's transport speed to EC46's 10 m speed over the 11 days both
%%% cover (kept within 1-2), so the two parts join without a jump in strength. Precipitation
%%% is EC46's 6-hour total over 6. The field's extended_from says where EC46 takes over:
%%% its skill is far lower than the first days'. EC46 is fetched once a day (it updates daily),
%%% 31 days counting ~2.2 calls a location: 20 points every 7 s, ~1 650 calls a day.
%%%
%%% Open-Meteo's free tier allows 600 calls a minute, 5 000 an hour, 10 000 a day, and each
%%% location is a call: the grid is fetched 50 points every 7 s (~430 a minute, ~2 min in all),
%%% a 429 waits 30 min, and the field is saved in the data directory, so a restart within
%%% 3 h of the last fetch reuses it and costs no calls.
%%%
%%% The field is kept in persistent_term: it changes every 3 h and is read by every
%%% puff and particle step and every receptor. The grid and the hours are regular, so a place
%%% and a time are found by arithmetic, and each hour is one binary of float32 values
%%% (20 bytes a point: U, V, PrecipMmH, CloudPct, Temp2mC, row-major lat × lon): 264 hours
%%% take ~4 MB, where tuples of floats took ~160 MB.
%%%   #{format => 2, lats, lons :: tuple(float()), times :: tuple(unix s),
%%%     data :: tuple(per hour) of binary(), fetched_at}
-module(radmon_wind).
-behaviour(gen_server).

-export([start_link/0, field/0, sample/4, grid_at/1, make/4, compose/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(URL, "https://api.open-meteo.com/v1/forecast").
-define(LATS, [12.0 + 3.0 * I || I <- lists:seq(0, 21)]).
-define(LONS, [-30.0 + 3.0 * I || I <- lists:seq(0, 33)]).
-define(BATCH, 50).
-define(BATCH_GAP_MS, 7000).
-define(REFRESH_S, 3 * 3600).
-define(RETRY_MS, 10 * 60 * 1000).
-define(RATE_LIMITED_MS, 30 * 60 * 1000).
-define(PT_KEY, {?MODULE, field}).
-define(EXT_URL, "https://seasonal-api.open-meteo.com/v1/seasonal").
-define(EXT_DAYS, 31).
-define(EXT_BATCH, 20).
-define(EXT_REFRESH_S, 24 * 3600).
-define(FORECAST_DAYS, 11).
-define(PT_BYTES, 20).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

field() -> persistent_term:get(?PT_KEY, undefined).

%% {U, V, Precip, Cloud, Temp} at a place and time: bilinear in space, linear in time,
%% clamped to the grid and to the forecast window.
sample(#{lats := Lats, lons := Lons, times := Ts, data := D}, Lat, Lng, T) ->
    {I0, I1, Fi} = reg(element(1, Lats), element(2, Lats) - element(1, Lats), tuple_size(Lats), Lat),
    {J0, J1, Fj} = reg(element(1, Lons), element(2, Lons) - element(1, Lons), tuple_size(Lons), Lng),
    {K0, K1, Fk} = reg(element(1, Ts), 3600, tuple_size(Ts), T),
    NL = tuple_size(Lons),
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

%% A field from its axes and, per hour, the points' {U, V, P, C, T} in row-major order
%% (the fetch builds it this way; so do the tests).
make(Lats, Lons, Times, RowFun) ->
    Data = list_to_tuple([<< <<U:32/float, V:32/float, P:32/float, C:32/float, Tc:32/float>>
                             || {U, V, P, C, Tc} <- RowFun(K) >>
                          || K <- lists:seq(1, length(Times))]),
    #{format => 2, lats => list_to_tuple(Lats), lons => list_to_tuple(Lons),
      times => list_to_tuple(Times), data => Data, fetched_at => erlang:system_time(second)}.

%% The whole grid at the forecast hour nearest to T, for the map.
grid_at(T) ->
    case field() of
        undefined -> undefined;
        #{lats := Lats, lons := Lons, times := Ts, data := D, fetched_at := F} ->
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
              rows => tuple_size(Lats), cols => NL, points => Pts}
    end.

%% ── gen_server ────────────────────────────────────────────────────────────

init([]) ->
    %% saved parts younger than their refresh interval are used as they are
    Now = erlang:system_time(second),
    Fc = case load(saved_file(), ?REFRESH_S) of
             {ok, #{fetched_at := At} = F} ->
                 logger:info("[wind] using the saved forecast (~b min old)", [(Now - At) div 60]),
                 erlang:send_after(max(0, ?REFRESH_S - (Now - At)) * 1000, self(), refresh),
                 F;
             none -> self() ! refresh, undefined
         end,
    Ext = case load(ext_file(), ?EXT_REFRESH_S) of
              {ok, #{fetched_at := Ae} = E} ->
                  erlang:send_after(max(0, ?EXT_REFRESH_S - (Now - Ae)) * 1000, self(), refresh_ext),
                  E;
              none -> erlang:send_after(60_000, self(), refresh_ext), undefined
          end,
    S = #{fc => Fc, ext => Ext},
    publish(S),
    {ok, S}.

saved_file() -> filename:join(radmon_config:data_dir(), "wind_field.bin").
ext_file() -> filename:join(radmon_config:data_dir(), "wind_ext.bin").

load(File, MaxAge) ->
    try
        {ok, Bin} = file:read_file(File),
        #{format := 2, fetched_at := At} = T = binary_to_term(Bin, [safe]),
        case erlang:system_time(second) - At < MaxAge of
            true  -> {ok, T};
            false -> none
        end
    catch _:_ -> none
    end.

%% The field everyone reads: the forecast, continued by EC46 when both are there.
publish(#{fc := undefined}) -> ok;
publish(#{fc := Fc, ext := Ext}) ->
    Field = compose(Fc, Ext),
    persistent_term:put(?PT_KEY, Field),
    radmon_plume:wind_updated(),
    ok.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(refresh, S) ->
    Self = self(),
    spawn_link(fun() -> Self ! {fetched, safe_fetch()} end),
    {noreply, S};
handle_info(refresh_ext, S) ->
    Self = self(),
    spawn_link(fun() -> Self ! {fetched_ext, safe(fun fetch_ext/0)} end),
    {noreply, S};
handle_info({fetched, {ok, Fc}}, S) ->
    _ = file:write_file(saved_file(), term_to_binary(Fc, [compressed])),
    S1 = S#{fc := Fc},
    publish(S1),
    #{times := Ts} = persistent_term:get(?PT_KEY),
    logger:info("[wind] forecast updated: ~b points x ~b hours (~b with EC46)",
                [tuple_size(maps:get(lats, Fc)) * tuple_size(maps:get(lons, Fc)),
                 tuple_size(maps:get(times, Fc)), tuple_size(Ts)]),
    erlang:send_after(?REFRESH_S * 1000, self(), refresh),
    {noreply, S1};
handle_info({fetched_ext, {ok, Ext}}, S) ->
    _ = file:write_file(ext_file(), term_to_binary(Ext, [compressed])),
    S1 = S#{ext := Ext},
    publish(S1),
    logger:info("[wind] EC46 extended range updated: ~b steps of 6 h", [length(maps:get(times, Ext))]),
    erlang:send_after(?EXT_REFRESH_S * 1000, self(), refresh_ext),
    {noreply, S1};
handle_info({fetched_ext, {error, Why}}, S) ->
    logger:warning("[wind] EC46 fetch failed, next try in 1 h: ~p", [Why]),
    erlang:send_after(3600_000, self(), refresh_ext),
    {noreply, S};
handle_info({fetched, {error, {http, 429}}}, S) ->
    logger:warning("[wind] Open-Meteo rate limit reached, next try in 30 min"),
    erlang:send_after(?RATE_LIMITED_MS, self(), refresh),
    {noreply, S};
handle_info({fetched, {error, Why}}, S) ->
    logger:warning("[wind] forecast fetch failed, keeping the previous one: ~p", [Why]),
    erlang:send_after(?RETRY_MS, self(), refresh),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

%% ── Fetch ─────────────────────────────────────────────────────────────────

safe_fetch() -> safe(fun fetch/0).

safe(F) ->
    try F() catch C:E -> {error, {C, E}} end.

fetch() ->
    Coords = [{La, Lo} || La <- ?LATS, Lo <- ?LONS],
    batches(chunks(Coords, ?BATCH), []).

%% Batch after batch, paced; the first failure ends the fetch (a partial field would be
%% wrong, the old one is kept).
batches(Bs, Acc) -> batches(Bs, Acc, fun fetch_batch/1, fun build/1).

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

fetch_batch(Coords) ->
    Join = fun(L) -> lists:join(",", [float_to_list(X, [{decimals, 1}]) || X <- L]) end,
    Url = lists:flatten([?URL, "?latitude=", Join([La || {La, _} <- Coords]),
        "&longitude=", Join([Lo || {_, Lo} <- Coords]),
        "&hourly=wind_speed_10m,wind_direction_10m,wind_speed_850hPa,wind_direction_850hPa,"
        "precipitation,cloud_cover,temperature_2m",
        "&wind_speed_unit=ms&timeformat=unixtime&timezone=GMT&forecast_days=",
        integer_to_list(?FORECAST_DAYS)]),
    case radmon_http:get_json(Url, 60_000) of
        {ok, L} when is_list(L), length(L) =:= length(Coords) -> {ok, [hourly(P) || P <- L]};
        {ok, #{<<"hourly">> := _} = One} when length(Coords) =:= 1 -> {ok, [hourly(One)]};
        {ok, #{<<"reason">> := R}} -> {error, R};
        {ok, _} -> {error, unexpected_format};
        Err -> Err
    end.

%% One point's series: {Times, [{U, V, P, C, T}]}
hourly(#{<<"hourly">> := H}) ->
    G = fun(K) -> maps:get(K, H, []) end,
    Ts = G(<<"time">>),
    Rows = lists:zipwith3(fun(S10, D10, {S85, D85, {P, C, Tc}}) ->
        {U, V} = transport(S10, D10, S85, D85),
        {U, V, num(P), num(C), num(Tc)}
    end, G(<<"wind_speed_10m">>), G(<<"wind_direction_10m">>),
        lists:zip3(G(<<"wind_speed_850hPa">>), G(<<"wind_direction_850hPa">>),
                   lists:zip3(G(<<"precipitation">>), G(<<"cloud_cover">>), G(<<"temperature_2m">>)))),
    {Ts, Rows}.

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

build([{Ts, _} | _] = Series) ->
    NT = length(Ts),
    Regular = Ts =:= [hd(Ts) + 3600 * I || I <- lists:seq(0, NT - 1)],
    case Regular andalso lists:all(fun({T, R}) -> T =:= Ts andalso length(R) =:= NT end, Series) of
        false -> {error, ragged_series};
        true ->
            Cols = [list_to_tuple(R) || {_, R} <- Series],
            {ok, make(?LATS, ?LONS, Ts, fun(K) -> [element(K, C) || C <- Cols] end)}
    end.

%% ── EC46 extended range ───────────────────────────────────────────────────

fetch_ext() ->
    Coords = [{La, Lo} || La <- ?LATS, Lo <- ?LONS],
    batches(chunks(Coords, ?EXT_BATCH), [], fun fetch_ext_batch/1, fun build_ext/1).

fetch_ext_batch(Coords) ->
    Join = fun(L) -> lists:join(",", [float_to_list(X, [{decimals, 1}]) || X <- L]) end,
    Url = lists:flatten([?EXT_URL, "?latitude=", Join([La || {La, _} <- Coords]),
        "&longitude=", Join([Lo || {_, Lo} <- Coords]),
        "&models=ecmwf_ec46_ensemble_mean",
        "&hourly=wind_u_component_10m,wind_v_component_10m,precipitation,cloud_cover,temperature_2m",
        "&wind_speed_unit=ms&timeformat=unixtime&timezone=GMT&forecast_days=",
        integer_to_list(?EXT_DAYS)]),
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

%% The forecast's hours, then EC46's from the hour after the forecast ends, hourly.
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
