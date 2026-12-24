-module(radmon_dispersion_tests).
-include_lib("eunit/include/eunit.hrl").

%% A uniform 10 m/s westerly (blowing east), dry, overcast, over 24 h.
field() ->
    Lats = [30.0 + 3.0 * I || I <- lists:seq(0, 14)],
    Lons = [-24.0 + 3.0 * I || I <- lists:seq(0, 23)],
    T0 = 1_800_000_000 - 1_800_000_000 rem 3600,
    Ts = [T0 + H * 3600 || H <- lists:seq(0, 24)],
    Row = list_to_tuple([{10.0, 0.0, 0.0, 95.0, 12.0} || _ <- Lats, _ <- Lons]),
    #{lats => list_to_tuple(Lats), lons => list_to_tuple(Lons), times => list_to_tuple(Ts),
      data => list_to_tuple([Row || _ <- Ts]), fetched_at => T0}.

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
