-module(radmon_dispersion_tests).
-include_lib("eunit/include/eunit.hrl").

%% A uniform 10 m/s westerly (blowing east), dry, overcast, over 24 h.
field() ->
    Lats = [30.0 + 3.0 * I || I <- lists:seq(0, 14)],
    Lons = [-24.0 + 3.0 * I || I <- lists:seq(0, 23)],
    T0 = 1_800_000_000 - 1_800_000_000 rem 3600,
    Ts = [T0 + H * 3600 || H <- lists:seq(0, 24)],
    Row = [{10.0, 0.0, 0.0, 95.0, 12.0} || _ <- Lats, _ <- Lons],
    radmon_wind:make(Lats, Lons, Ts, fun(_) -> Row end).

opts() -> #{sigma_y0 => 5000.0, sigma_z0 => 200.0, depletion_tau_h => 48.0}.

puff_moves_downwind_and_dilutes_test() ->
    F = field(),
    #{times := Ts} = F,
    T0 = element(1, Ts),
    Track = radmon_dispersion:track(F, {45.0, 10.0}, T0, T0 + 6 * 3600, {1.0, 0.0}, opts()),
    ?assertEqual(7, length(Track)),
    [{_, La0, Lo0, _, F0} | _] = Track,
    {_, La6, Lo6, Sy6, F6} = lists:last(Track),
    ?assertEqual(1.0, F0),
    %% 10 m/s for 6 h = 216 km east, latitude unchanged
    ?assert(abs(radmon_geo:distance_km(La0, Lo0, La6, Lo6) - 216.0) < 3.0),
    ?assert(abs(La6 - 45.0) < 0.01),
    ?assert(Lo6 > Lo0),
    ?assert(Sy6 > 5000.0),
    ?assert(F6 < 0.2),
    Fs = [X || {_, _, _, _, X} <- Track],
    ?assertEqual(Fs, lists:reverse(lists:sort(Fs))).

rain_scavenges_test() ->
    ?assertEqual(0.0, radmon_dispersion:wet_lambda(0.0)),
    ?assert(radmon_dispersion:wet_lambda(5.0) > radmon_dispersion:wet_lambda(1.0)).

stability_test() ->
    ?assertEqual($D, radmon_dispersion:stability(2.0, 95, 50.0)),
    ?assertEqual($A, radmon_dispersion:stability(1.0, 10, 65.0)),
    ?assertEqual($F, radmon_dispersion:stability(1.0, 10, -10.0)).

solar_elevation_test() ->
    %% Summer solstice, local noon at 45°N ≈ 68.4°
    {ok, T} = {ok, calendar:rfc3339_to_system_time("2026-06-21T12:00:00Z")},
    E = radmon_dispersion:solar_elevation(45.0, 0.0, T),
    ?assert(abs(E - 68.4) < 1.0).

wind_sample_is_bilinear_test() ->
    F = field(),
    #{times := Ts} = F,
    ?assertMatch({U, V, _, _, 12.0} when abs(U - 10.0) < 1.0e-9 andalso abs(V) < 1.0e-9,
                 radmon_wind:sample(F, 44.2, 11.7, element(3, Ts) + 1800)).

%% The forecast continued by EC46: hourly after the forecast's end, EC46's 10 m wind scaled to
%% the forecast's transport strength (here 5 m/s against 10: factor 2, the cap), rain per hour.
ec46_continues_the_forecast_test() ->
    Lats = [30.0 + 3.0 * I || I <- lists:seq(0, 14)],
    Lons = [-24.0 + 3.0 * I || I <- lists:seq(0, 23)],
    T0 = 1_800_000_000 - 1_800_000_000 rem 86400,
    Fc = radmon_wind:make(Lats, Lons, [T0 + H * 3600 || H <- lists:seq(0, 24)],
                          fun(_) -> [{10.0, 0.0, 0.0, 50.0, 5.0} || _ <- Lats, _ <- Lons] end),
    ETs = [T0 + K * 21600 || K <- lists:seq(0, 12)],               %% 3 days, 6-hourly
    Col = list_to_tuple([{5.0, 0.0, 1.5, 80.0, 2.0} || _ <- ETs]),  %% P already per hour
    Ext = #{format => 2, times => ETs, cols => list_to_tuple([Col || _ <- Lats, _ <- Lons]), fetched_at => T0},
    #{times := Ts, extended_from := From} = F = radmon_wind:compose(Fc, Ext),
    ?assertEqual(T0 + 25 * 3600, From),
    ?assertEqual(T0 + 72 * 3600, element(tuple_size(Ts), Ts)),
    ?assertEqual(73, tuple_size(Ts)),
    {U, V, P, C, _} = radmon_wind:sample(F, 45.0, 10.0, T0 + 50 * 3600),
    ?assert(abs(U - 10.0) < 1.0e-4 andalso abs(V) < 1.0e-6),
    ?assert(abs(P - 1.5) < 1.0e-6 andalso abs(C - 80.0) < 1.0e-4),
    %% without EC46 the forecast is unchanged
    ?assertMatch(#{extended_from := null}, radmon_wind:compose(Fc, undefined)).

%% Europe and the hemisphere: Europe's wind inside it, the world's outside, blended across the
%% outer 3°; the world grid wraps across the date line.
europe_and_world_test() ->
    T0 = 1_800_000_000 - 1_800_000_000 rem 3600,
    Ts = [T0 + H * 3600 || H <- lists:seq(0, 24)],
    ELa = [12.0 + 3.0 * I || I <- lists:seq(0, 21)], ELo = [-30.0 + 3.0 * I || I <- lists:seq(0, 33)],
    WLa = [6.0 * I || I <- lists:seq(0, 15)], WLo = [-180.0 + 6.0 * I || I <- lists:seq(0, 59)],
    E = radmon_wind:make(ELa, ELo, Ts, fun(_) -> [{10.0, 0.0, 0.0, 0.0, 0.0} || _ <- ELa, _ <- ELo] end),
    %% world: U = -5, except the last column (174°E) at +7, to see the wrap
    W = radmon_wind:make(WLa, WLo, Ts, fun(_) -> [{case Lo of 174.0 -> 7.0; _ -> -5.0 end, 0.0, 0.0, 0.0, 0.0}
                                                  || _ <- WLa, Lo <- WLo] end),
    F = E#{world => W},
    U = fun(La, Lo) -> element(1, radmon_wind:sample(F, La, Lo, T0 + 1800)) end,
    ?assert(abs(U(45.0, 20.0) - 10.0) < 1.0e-6),               %% inside Europe
    ?assert(abs(U(45.0, 120.0) + 5.0) < 1.0e-6),               %% Asia
    ?assert(abs(U(45.0, 67.5) - 2.5) < 1.0e-4),                %% half-way into Europe's 3° edge
    ?assert(abs(U(45.0, 177.0) - 1.0) < 1.0e-4),               %% between 174°E (+7) and 180° = -180° (-5)
    ?assert(abs(U(45.0, -183.0) - 1.0) < 1.0e-4),              %% the same place, written west
    ?assertEqual(T0 + 24 * 3600, radmon_wind:last_time(F)).
