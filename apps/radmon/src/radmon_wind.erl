%%% Hourly wind, precipitation and temperature forecast over Europe, the Mediterranean and the
%%% nearest parts of Africa and Asia, from Open-Meteo (free, no key), on a 3° grid:
%%% 22 latitudes (12–75°N) × 34 longitudes (30°W–69°E) = 748 points, 72 h ahead, refreshed
%%% every 3 h (≈6 000 calls a day, under the free tier's 10 000).
%%%
%%% Transport wind = mean of the 10 m and the 850 hPa wind (a boundary-layer average);
%%% where 850 hPa is missing (terrain above it), the 10 m wind alone.
%%%
%%% Open-Meteo's free tier allows 600 calls a minute, 5 000 an hour, 10 000 a day, and each
%%% location is a call: the grid is fetched 50 points every 7 s (~430 a minute, ~2 min in all),
%%% a 429 waits 30 min, and the field is saved in the data directory, so a restart within
%%% 3 h of the last fetch reuses it and costs no calls.
%%%
%%% The field is kept in persistent_term: it changes every 3 h and is read by every
%%% puff step and every receptor.
%%%   #{lats, lons :: tuple(float()), times :: tuple(unix s),
%%%     data :: tuple(per time) of tuple(per point, row-major lat×lon) of
%%%             {U, V, PrecipMmH, CloudPct, Temp2mC}, fetched_at}
-module(radmon_wind).
-behaviour(gen_server).

-export([start_link/0, field/0, sample/4, grid_at/1]).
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

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

field() -> persistent_term:get(?PT_KEY, undefined).

%% {U, V, Precip, Cloud, Temp} at a place and time: bilinear in space, linear in time,
%% clamped to the grid and to the forecast window.
sample(#{lats := Lats, lons := Lons, times := Ts, data := D}, Lat, Lng, T) ->
    {I0, I1, Fi} = locate(Lats, Lat),
    {J0, J1, Fj} = locate(Lons, Lng),
    {K0, K1, Fk} = locate(Ts, T),
    NL = tuple_size(Lons),
    Sp = fun(K) ->
        Row = element(K, D),
        At = fun(I, J) -> element((I - 1) * NL + J, Row) end,
        lerp(lerp(At(I0, J0), At(I0, J1), Fj), lerp(At(I1, J0), At(I1, J1), Fj), Fi)
    end,
    lerp(Sp(K0), Sp(K1), Fk).

%% The whole grid at the forecast hour nearest to T, for the map.
grid_at(T) ->
    case field() of
        undefined -> undefined;
        #{lats := Lats, lons := Lons, times := Ts, data := D, fetched_at := F} ->
            {K, _, _} = locate(Ts, T),
            Row = element(K, D),
            NL = tuple_size(Lons),
            Pts = [begin
                       {U, V, P, C, Tc} = element((I - 1) * NL + J, Row),
                       #{lat => element(I, Lats), lng => element(J, Lons),
                         u => r2(U), v => r2(V), precip => r2(P), cloud => round(C), temp => r2(Tc)}
                   end || I <- lists:seq(1, tuple_size(Lats)), J <- lists:seq(1, NL)],
            #{time => element(K, Ts), times => tuple_to_list(Ts), fetched_at => F,
              rows => tuple_size(Lats), cols => NL, points => Pts}
    end.

%% ── gen_server ────────────────────────────────────────────────────────────

init([]) ->
    %% a saved field younger than the refresh interval is used as it is
    case load_saved() of
        {ok, #{fetched_at := At} = Field} ->
            persistent_term:put(?PT_KEY, Field),
            Age = erlang:system_time(second) - At,
            logger:info("[wind] using the saved forecast (~b min old)", [Age div 60]),
            radmon_plume:wind_updated(),
            erlang:send_after(max(0, ?REFRESH_S - Age) * 1000, self(), refresh);
        none ->
            self() ! refresh
    end,
    {ok, #{}}.

saved_file() -> filename:join(radmon_config:data_dir(), "wind_field.bin").

load_saved() ->
    try
        {ok, Bin} = file:read_file(saved_file()),
        #{fetched_at := At} = Field = binary_to_term(Bin, [safe]),
        case erlang:system_time(second) - At < ?REFRESH_S of
            true  -> {ok, Field};
            false -> none
        end
    catch _:_ -> none
    end.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(refresh, S) ->
    Self = self(),
    spawn_link(fun() -> Self ! {fetched, safe_fetch()} end),
    {noreply, S};
handle_info({fetched, {ok, Field}}, S) ->
    persistent_term:put(?PT_KEY, Field),
    _ = file:write_file(saved_file(), term_to_binary(Field, [compressed])),
    logger:info("[wind] forecast updated: ~b points x ~b hours",
                [tuple_size(element(1, maps:get(data, Field))), tuple_size(maps:get(times, Field))]),
    radmon_plume:wind_updated(),
    erlang:send_after(?REFRESH_S * 1000, self(), refresh),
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

safe_fetch() ->
    try fetch() catch C:E -> {error, {C, E}} end.

fetch() ->
    Coords = [{La, Lo} || La <- ?LATS, Lo <- ?LONS],
    batches(chunks(Coords, ?BATCH), []).

%% Batch after batch, paced; the first failure ends the fetch (a partial field would be
%% wrong, the old one is kept).
batches([], Acc) -> build(lists:append(lists:reverse(Acc)));
batches([B | Rest], Acc) ->
    case retry(fun() -> fetch_batch(B) end, 3) of
        {ok, L} ->
            Rest =/= [] andalso timer:sleep(?BATCH_GAP_MS),
            batches(Rest, [L | Acc]);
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
        "&wind_speed_unit=ms&timeformat=unixtime&timezone=GMT&forecast_days=3"]),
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
    case lists:all(fun({T, R}) -> T =:= Ts andalso length(R) =:= NT end, Series) of
        false -> {error, ragged_series};
        true ->
            Cols = [list_to_tuple(R) || {_, R} <- Series],
            Data = list_to_tuple([list_to_tuple([element(K, C) || C <- Cols])
                                  || K <- lists:seq(1, NT)]),
            {ok, #{lats => list_to_tuple(?LATS), lons => list_to_tuple(?LONS),
                   times => list_to_tuple(Ts), data => Data,
                   fetched_at => erlang:system_time(second)}}
    end.

%% ── Helpers ───────────────────────────────────────────────────────────────

%% Index pair and fraction of X on an ascending axis (1-based), clamped.
locate(Axis, X) ->
    N = tuple_size(Axis),
    if X =< element(1, Axis) -> {1, 1, 0.0};
       X >= element(N, Axis) -> {N, N, 0.0};
       true                  -> scan(Axis, X, 2)
    end.

scan(A, X, I) ->
    case element(I, A) >= X of
        true ->
            Lo = element(I - 1, A),
            {I - 1, I, (X - Lo) / (element(I, A) - Lo)};
        false -> scan(A, X, I + 1)
    end.

lerp(A, B, F) ->
    G = 1.0 - F,
    list_to_tuple([X * G + Y * F || {X, Y} <- lists:zip(tuple_to_list(A), tuple_to_list(B))]).

num(X) when is_number(X) -> float(X);
num(_) -> 0.0.

chunks([], _) -> [];
chunks(L, N) when length(L) =< N -> [L];
chunks(L, N) -> {H, T} = lists:split(N, L), [H | chunks(T, N)].

r2(X) -> round(X * 100) / 100.
