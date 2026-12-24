%% The release simulation's physics on a uniform 10 m/s westerly: the plume goes east, activity
%% is conserved (airborne + deposited + decayed = released), a task is reproducible.
-module(radmon_sim_tests).
-include_lib("eunit/include/eunit.hrl").

field(Rain) ->
    Lats = [30.0 + 3.0 * I || I <- lists:seq(0, 14)],
    Lons = [-24.0 + 3.0 * I || I <- lists:seq(0, 23)],
    T0 = 1_800_000_000 - 1_800_000_000 rem 3600,
    Ts = [T0 + H * 3600 || H <- lists:seq(0, 30)],
    Row = [{10.0, 0.0, Rain, 95.0, 10.0} || _ <- Lats, _ <- Lons],
    {T0, radmon_wind:make(Lats, Lons, Ts, fun(_) -> Row end)}.

spec(T0, Nu) ->
    {ok, N} = radmon_nuclides:get(Nu),
    #{lat => 45.0, lng => 10.0, t0 => T0, hours => 24, release_s => 3600.0, height_m => 20.0,
      activity_bq => 1.0e15, nuclide => N}.

run(Field, Spec, Seed) ->
    radmon_sim_task:run({Field, Spec, {1.0, 0.0}, Seed, 300, 300}, #{home => node()}).

plume_goes_downwind_test() ->
    {T0, F} = field(0.0),
    Frames = run(F, spec(T0, <<"cs137">>), {1, 1, 1}),
    ?assertEqual(9, length(Frames)),                       %% 0, 3, ..., 24 h
    #{air := Air} = lists:nth(5, Frames),                  %% +12 h: 10 m/s × 12 h ≈ 432 km east
    {SumW, SumLng} = maps:fold(fun(C, A, {W, L}) ->
        {_, Lo} = radmon_sim_task:cell_center(C), {W + A, L + A * Lo} end, {0.0, 0.0}, Air),
    MeanLng = SumLng / SumW,
    ?assert(MeanLng > 13.5 andalso MeanLng < 16.5).        %% 10°E + ~5.5° (at 45°N), ± turbulence

activity_is_conserved_test() ->
    {T0, F} = field(2.0),                                  %% rain: washout as well as dry deposition
    Spec = spec(T0, <<"i131">>),
    Frames = run(F, Spec, {1, 1, 1}),
    #{t := T, airborne_bq := Ab, ground := G} = lists:last(Frames),
    Dep = lists:sum(maps:values(G)),
    #{half_life_s := Half} = maps:get(nuclide, Spec),
    %% everything released ~23.5 h before the end on average; deposits decay the same way
    Expected = 1.0e15 * math:exp(-math:log(2) / Half * (T - T0 - 1800)),
    ?assert(Dep > 0.05 * Expected),                        %% rain moved a real share down
    ?assert(abs((Ab + Dep) - Expected) / Expected < 0.02).

reproducible_test() ->
    {T0, F} = field(0.0),
    Spec = spec(T0, <<"cs137">>),
    ?assertEqual(run(F, Spec, {2, 3, 4}), run(F, Spec, {2, 3, 4})),
    ?assertNotEqual(run(F, Spec, {2, 3, 4}), run(F, Spec, {2, 3, 5})).

%% A particle crossing the grid's edge leaves; its activity is counted, so the totals still close.
leaving_the_grid_is_counted_test() ->
    {T0, F} = field(0.0),
    {ok, N} = radmon_nuclides:get(<<"xe133">>),                %% no deposition: all airborne or gone
    Spec = #{lat => 45.0, lng => 40.0, t0 => T0, hours => 30, release_s => 600.0, height_m => 20.0,
             activity_bq => 1.0e15, nuclide => N},               %% 5° from the east edge at 10 m/s
    Last = lists:last(run(F, Spec, {1, 1, 1})),
    #{t := T, airborne_bq := Ab, left_bq := Left, pts := Pts} = Last,
    Expected = 1.0e15 * math:exp(-math:log(2) / maps:get(half_life_s, N) * (T - T0 - 300)),
    ?assert(Left > 0.5 * Expected),
    ?assert(abs(Ab + Left - Expected) / Expected < 0.02),
    [?assert(Lo =< 45.0) || {_, Lo, _} <- Pts].

noble_gas_never_deposits_test() ->
    {T0, F} = field(5.0),
    #{ground := G} = lists:last(run(F, spec(T0, <<"xe133">>), {1, 1, 1})),
    ?assertEqual(#{}, G).

%% The ensemble mean keeps the totals: over two identical members, deposited and airborne
%% activity are those of one; ground in Bq/m^2 times the cell areas gives the deposited Bq back.
merge_keeps_totals_test() ->
    {T0, F} = field(2.0),
    Spec = spec(T0, <<"cs137">>),
    R = run(F, Spec, {1, 1, 1}),
    #{airborne_bq := Ab, ground := G} = lists:last(R),
    [_ | _] = Merged = radmon_sims:merge([R, R], 2, maps:get(nuclide, Spec)),
    #{airborne_bq := MAb, deposited_bq := MDep, cells := Cells} = lists:last(Merged),
    Dep = lists:sum(maps:values(G)),
    ?assert(abs(MAb - Ab) / Ab < 1.0e-9),
    ?assert(abs(MDep - Dep) / Dep < 1.0e-9),
    ?assert(MDep + MAb < 1.0e15),
    FromCells = lists:sum([Gm2 * radmon_sim_task:cell_area(radmon_sim_task:cell(La, Lo))
                           || {La, Lo, _, _, Gm2} <- Cells]),
    ?assert(abs(FromCells - Dep) / Dep < 0.01).

validate_test() ->
    Ok = #{<<"lat">> => 42.7, <<"lng">> => 23.3, <<"nuclide">> => <<"cs137">>, <<"activity_bq">> => 1.0e15},
    ?assertMatch({ok, #{hours := 240, height_m := 50.0}}, radmon_sims:validate(Ok)),
    ?assertEqual({error, outside_region}, radmon_sims:validate(Ok#{<<"lat">> => -10})),
    ?assertEqual({error, unknown_nuclide}, radmon_sims:validate(Ok#{<<"nuclide">> => <<"pu239">>})),
    ?assertEqual({error, activity_out_of_range}, radmon_sims:validate(Ok#{<<"activity_bq">> => 1.0e25})),
    ?assertMatch({ok, #{hours := 720}}, radmon_sims:validate(Ok#{<<"hours">> => 720})),
    %% several sources: each inherits the top's fields, may override them
    {ok, #{sources := [A, B], activity_bq := Sum}} =
        radmon_sims:validate(Ok#{<<"sources">> => [#{<<"lat">> => 42.0, <<"lng">> => 25.0},
                                                   #{<<"lat">> => 45.0, <<"lng">> => 20.0, <<"nuclide">> => <<"i131">>,
                                                     <<"activity_bq">> => 2.0e15, <<"start_hours">> => 12}]}),
    ?assertMatch(#{nuclide := #{id := <<"cs137">>}, start_s := 0}, A),
    ?assertMatch(#{nuclide := #{id := <<"i131">>}, start_s := 43200}, B),
    ?assert(abs(Sum - 3.0e15) < 1.0),
    ?assertEqual({error, too_many_sources},
                 radmon_sims:validate(Ok#{<<"sources">> => [#{<<"lat">> => 42.0, <<"lng">> => 25.0} || _ <- lists:seq(1, 51)]})),
    ?assertEqual({error, hours_out_of_range}, radmon_sims:validate(Ok#{<<"hours">> => 721})).

particles_are_sampled_test() ->
    {T0, F} = field(0.0),
    Frames = run(F, spec(T0, <<"cs137">>), {1, 1, 1}),
    #{pts := Pts} = lists:nth(5, Frames),
    ?assert(length(Pts) > 50 andalso length(Pts) =< 300),
    [?assert(In =:= 0 orelse In =:= 1) || {_, _, In} <- Pts],
    {_, Lo, _} = hd(Pts),
    ?assert(Lo > 10.0).                                     %% moved east with the wind

%% Terrain: a 2,000 m ridge across 10.3-10.7°E, particles from 10.0°E on a 2.5 m/s westerly.
%% On a clear winter night (stable, class F: can climb ~125 m) the ridge holds them back; on
%% flat ground they go ~54 km east in 6 h; in neutral air at 10 m/s they pass over it.
ridge_blocks_stable_air_test_() ->
    {setup, fun() -> ok end, fun(_) -> radmon_terrain:put(undefined) end,
     fun(_) -> [fun ridge_cases/0] end}.

ridge_cases() ->
    T0 = 1_800_000_000 - 1_800_000_000 rem 86400,               %% 00:00 UTC, 15 January: night
    Field = fun(U, Cloud) ->
        Lats = [30.0 + 3.0 * I || I <- lists:seq(0, 14)], Lons = [-24.0 + 3.0 * I || I <- lists:seq(0, 23)],
        radmon_wind:make(Lats, Lons, [T0 + H * 3600 || H <- lists:seq(0, 12)],
                         fun(_) -> [{U, 0.0, 0.0, Cloud, 0.0} || _ <- Lats, _ <- Lons] end)
    end,
    Ridge = radmon_terrain:make(40.0, 8.0, 0.1, {101, 51},
                                [case Lo >= 10.3 andalso Lo =< 10.7 of true -> 2000; false -> 0 end
                                 || I <- lists:seq(0, 100), _ <- [I], J <- lists:seq(0, 50), Lo <- [8.0 + 0.1 * J]]),
    {ok, N} = radmon_nuclides:get(<<"xe133">>),
    Spec = #{lat => 45.0, lng => 10.0, t0 => T0, hours => 6, release_s => 600.0, height_m => 10.0,
             activity_bq => 1.0e15, nuclide => N},
    MeanLng = fun(F) ->
        #{pts := Pts} = lists:last(run(F, Spec, {1, 1, 1})),
        lists:sum([Lo || {_, Lo, _} <- Pts]) / length(Pts)
    end,
    radmon_terrain:put(undefined),
    Flat = MeanLng(Field(2.5, 0.0)),
    radmon_terrain:put(Ridge),
    Blocked = MeanLng(Field(2.5, 0.0)),
    Neutral = MeanLng(Field(10.0, 95.0)),
    ?assert(Flat > 10.55),                                      %% ~10.69 without terrain
    ?assert(Blocked < 10.35),                                   %% held west of the ridge
    ?assert(Neutral > 12.0).                                    %% neutral air goes over

%% Several sources on eSE, on a peer node: one entity per source and wind variant, stepped by
%% eSE's clock; the merged totals close (Cs-137 hardly decays in a day, I-131 by 8 %), and the
%% cluster manager's sum agrees with the frames.
multi_source_on_ese_test_() ->
    {timeout, 120, fun() ->
        {T0, F} = field(0.0),
        S1 = spec(T0, <<"cs137">>),
        S2 = (spec(T0, <<"i131">>))#{lat => 50.0, lng => 5.0},
        {Frames, Info} = radmon_sim_node:run(F, undefined, [S1, S2], #{particles => 300}),
        ?assertEqual(9, length(Frames)),
        ?assertMatch(#{entities := 10}, Info),
        #{airborne_bq := Ab, deposited_bq := Dp, left_bq := Lf, cells := Cells} = lists:last(Frames),
        Expected = 1.0e15 + 1.0e15 * math:exp(-math:log(2) / (8.04 * 86400) * (24 * 3600 - 1800)),
        ?assert(abs(Ab + Dp + Lf - Expected) / Expected < 0.02),
        ?assert(length(Cells) > 10),
        #{manager_totals := #{airborne_bq := MAb}} = Info,
        ?assert(abs(MAb - Ab) / Ab < 0.01)
    end}.

%% Particles cross the date line: released at 175°E in a 20 m/s westerly on the hemisphere grid.
crosses_the_date_line_test() ->
    T0 = 1_800_000_000 - 1_800_000_000 rem 3600,
    Ts = [T0 + H * 3600 || H <- lists:seq(0, 30)],
    ELa = [30.0 + 3.0 * I || I <- lists:seq(0, 14)], ELo = [-24.0 + 3.0 * I || I <- lists:seq(0, 23)],
    WLa = [6.0 * I || I <- lists:seq(0, 15)], WLo = [-180.0 + 6.0 * I || I <- lists:seq(0, 59)],
    Row = fun(La, Lo) -> [{20.0, 0.0, 0.0, 95.0, 0.0} || _ <- La, _ <- Lo] end,
    F = (radmon_wind:make(ELa, ELo, Ts, fun(_) -> Row(ELa, ELo) end))#{world => radmon_wind:make(WLa, WLo, Ts, fun(_) -> Row(WLa, WLo) end)},
    {ok, N} = radmon_nuclides:get(<<"xe133">>),
    Spec = #{lat => 45.0, lng => 175.0, t0 => T0, hours => 12, release_s => 600.0, height_m => 10.0,
             activity_bq => 1.0e15, nuclide => N},
    #{pts := Pts, left_bq := Left} = lists:last(run(F, Spec, {1, 1, 1})),
    Los = [Lo || {_, Lo, _} <- Pts],
    ?assert(lists:all(fun(Lo) -> Lo >= -180.0 andalso Lo < 180.0 end, Los)),
    ?assert(length([x || Lo <- Los, Lo < 0]) > 0.9 * length(Los)),   %% 20 m/s × 12 h ≈ 11° east: past 180°
    ?assertEqual(0.0, Left).                                          %% nobody left the domain
