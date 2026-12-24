%%% Terrain heights for the simulations: NOAA ETOPO1 (1 arc-minute, ice-sheet surface; free to use
%%% and redistribute) sampled every 6th point, a 0.1° grid over the region (631 × 1001 points),
%%% fetched once from NOAA's ERDDAP and kept in the data directory (terrain.bin). The sea is 0.
%%%
%%% A second grid covers the Northern Hemisphere at 0.25° (stride 15, 361 x 1441), for particles
%%% that leave the region (terrain_world.bin); the region's grid wins where both exist.
%%%
%%% Kept in persistent_term: read by every particle step. Without it (not fetched yet, or NOAA
%%% unreachable) the ground is flat at 0 and the simulations run as before.
%%%   #{lat0, lng0, step, nlat, nlng, z :: binary of int16 metres, row-major lat × lng}
-module(radmon_terrain).

-export([load/0, grid/0, height/3, put/1, make/5]).

inside(#{lat0 := La0, lng0 := Lo0, step := S, nlat := NLa, nlng := NLo}, Lat, Lng) ->
    Lat >= La0 andalso Lng >= Lo0 andalso Lat =< La0 + S * (NLa - 1) andalso Lng =< Lo0 + S * (NLo - 1).

-define(URL, "https://coastwatch.pfeg.noaa.gov/erddap/griddap/etopo180.csv?"
             "altitude%5B(12):6:(75)%5D%5B(-30):6:(70)%5D").
%% the Northern Hemisphere at 0.25°, for particles beyond the region (361 x 1441)
-define(WORLD_URL, "https://coastwatch.pfeg.noaa.gov/erddap/griddap/etopo180.csv?"
                   "altitude%5B(0):15:(90)%5D%5B(-180):15:(180)%5D").
-define(KEY, {?MODULE, grid}).

grid() -> persistent_term:get(?KEY, undefined).
put(G) -> persistent_term:put(?KEY, G).

%% Load the saved grids, or fetch each once (in the background, at start).
load() ->
    [load_part(Part, File, Url) || {Part, File, Url} <- [{region, "terrain.bin", ?URL},
                                                         {world, "terrain_world.bin", ?WORLD_URL}]],
    ok.

load_part(Part, Name, Url) ->
    File = filename:join(radmon_config:data_dir(), Name),
    case catch binary_to_term(element(2, file:read_file(File)), [safe]) of
        #{z := _} = G -> put_part(Part, G), logger:info("[terrain] ~s loaded (~b x ~b)", [Part, maps:get(nlat, G), maps:get(nlng, G)]);
        _ ->
            spawn(fun() ->
                case fetch(Url) of
                    {ok, G} ->
                        _ = file:write_file(File, term_to_binary(G, [compressed])),
                        put_part(Part, G),
                        logger:info("[terrain] ~s fetched ETOPO1 (~b x ~b)", [Part, maps:get(nlat, G), maps:get(nlng, G)]);
                    Err -> logger:warning("[terrain] ~s not available, flat ground there: ~p", [Part, Err])
                end
            end)
    end.

%% The two grids together: #{region, world}, either may be undefined.
put_part(Part, G) ->
    Both = case grid() of #{region := _} = M -> M; _ -> #{region => undefined, world => undefined} end,
    put(Both#{Part => G}).

fetch(Url) ->
    case radmon_http:get_body(Url, 300_000) of
        {ok, Csv} ->
            [_Header, _Units | Rows] = binary:split(Csv, <<"\n">>, [global, trim_all]),
            Pts = [{binary_to_float(La), binary_to_float(Lo), max(0, round(num(Z)))}
                   || R <- Rows, [La, Lo, Z] <- [binary:split(R, <<",">>, [global])]],
            Lats = lists:usort([La || {La, _, _} <- Pts]),
            Lngs = lists:usort([Lo || {_, Lo, _} <- Pts]),
            NLat = length(Lats), NLng = length(Lngs),
            case NLat * NLng =:= length(Pts) of
                false -> {error, incomplete};
                true ->
                    Sorted = lists:sort(fun({A1, B1, _}, {A2, B2, _}) -> {A1, B1} =< {A2, B2} end, Pts),
                    {ok, make(hd(Lats), hd(Lngs), (lists:last(Lats) - hd(Lats)) / (NLat - 1),
                              {NLat, NLng}, [Z || {_, _, Z} <- Sorted])}
            end;
        Err -> Err
    end.

num(B) -> try binary_to_integer(B) catch _:_ -> binary_to_float(B) end.

%% A grid from its corner, step, size and heights (row-major lat × lng); also for tests.
make(Lat0, Lng0, Step, {NLat, NLng}, Heights) ->
    #{lat0 => Lat0, lng0 => Lng0, step => Step, nlat => NLat, nlng => NLng,
      z => << <<(max(-32768, min(32767, round(H)))):16/signed>> || H <- Heights >>}.

%% Ground height (m) at a place, bilinear; 0 outside the grid or without one. With both grids,
%% the region's where it has the place, else the hemisphere's.
height(undefined, _, _) -> 0.0;
height(#{region := R, world := W}, Lat, Lng) ->
    case R =/= undefined andalso inside(R, Lat, Lng) of
        true -> height(R, Lat, Lng);
        false -> height(W, Lat, Lng)
    end;
height(#{lat0 := La0, lng0 := Lo0, step := S, nlat := NLa, nlng := NLo, z := Z}, Lat, Lng) ->
    Fi = (Lat - La0) / S, Fj = (Lng - Lo0) / S,
    case Fi < 0 orelse Fj < 0 orelse Fi > NLa - 1 orelse Fj > NLo - 1 of
        true -> 0.0;
        false ->
            I = min(NLa - 2, trunc(Fi)), J = min(NLo - 2, trunc(Fj)), A = Fi - I, B = Fj - J,
            At = fun(Ii, Jj) -> Off = (Ii * NLo + Jj) * 2, <<_:Off/binary, H:16/signed, _/binary>> = Z, H end,
            (At(I, J) * (1 - B) + At(I, J + 1) * B) * (1 - A) + (At(I + 1, J) * (1 - B) + At(I + 1, J + 1) * B) * A
    end.
