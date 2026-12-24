%%% A release simulation's work for one ensemble member and one batch of particles, as a PQCF
%%% task (pq_task): plain data in, its frames out, the same on any node.
%%%
%%% Lagrangian particles, 30-minute steps:
%%%   transport   one PQCF stochastic step (pq_sde:split_step): the drift d(lat, lng)/dt =
%%%   + turbulence (V, U / cos lat) / 111 195 m on the member's forecast wind (speed scaled,
%%%               direction turned) by RK4, then the noise of a horizontal random walk with
%%%               K_h = 10^4 m^2/s: b = sqrt(2 K_h) / 111 195 m per sqrt(s), lng over cos lat
%%%   vertical    a particle inside the mixing layer is well mixed in it (a new height above
%%%               the ground each step: the layer follows the terrain); one above it keeps its
%%%               altitude above sea level, so rising ground or a growing layer reaches it.
%%%               Layer depth from the stability class (radmon_dispersion)
%%%   terrain     ETOPO1 heights (radmon_terrain). In stable air (classes E, F: N = 0.012,
%%%               0.02 s^-1) a particle inside the layer can climb about U/N (the dividing
%%%               streamline height); where the step would take it to ground higher than its
%%%               altitude + U/N it is blocked: turned along the slope (45°, then 90°, either
%%%               way, shorter) or held. Neutral and unstable air pass over
%%%   losses      decay e^(-λ dt); inside the layer, dry deposition 1 - e^(-v_d dt / H);
%%%               under rain, washout 1 - e^(-Λ(P) dt); deposited activity goes to the ground
%%%               cell under the particle and decays there
%%% Domain: a particle that crosses the weather grid's edge leaves the simulation (there is no
%%% wind for it beyond); its activity is counted as left_bq, decaying like the rest.
%%% Release: the particles leave the source evenly over the release duration, each carrying
%%% Q / particles-per-member, starting at the release height.
%%%
%%% Frames every 3 h on a 0.5° grid: ground-level air concentration (Bq/m^3, the activity of
%%% the particles in the layer over the cell's area × layer depth) and ground deposition
%%% (Bq/m^2), and a sample of particle positions (near the ground or aloft) to draw.
%%% Every random number comes from the task's seeded pq_sde stream (three normals a
%%% particle a step: two for the walk, one made uniform through its CDF for the height in the
%%% layer), so a task always gives the same result.
-module(radmon_sim_task).
-behaviour(pq_task).

-export([run/2, describe/1, new/6, advance/3, take_frames/1, cell/2, cell_center/1, cell_area/1]).

-define(DT, 1800).
-define(FRAME_S, (3 * 3600)).
-define(KH, 1.0e4).
-define(M_PER_DEG, 111_195.0).
-define(DEG, 0.017453292519943295).
-define(CELL, 0.5).
-define(LAT0, 12.0).
-define(LNG0, -30.0).
-define(SAMPLE, 100).          %% particles a task shows per frame

run({Field, Spec, Member, Seed, N, PerMember}, _Ctx) ->
    St = advance(new(Field, Spec, Member, Seed, N, PerMember),
                 maps:get(t0, Spec) + maps:get(hours, Spec) * 3600, Field),
    {Frames, _} = take_frames(St),
    Frames.

%% A run's state without the weather field or the terrain (an eSE owner keeps it and snapshots
%% it every step): its particles, ground, random stream, and the frames not taken yet.
%% A source may start later than the run (start_s after t0).
new(Field, Spec, Member, Seed, N, PerMember) ->
    #{lat := SLat, lng := SLng, t0 := T0, release_s := RelS, height_m := Z0, activity_bq := Q} = Spec,
    Start = T0 + maps:get(start_s, Spec, 0),
    Mass = Q / PerMember,
    %% particle: {ReleaseT, Lat, Lng, Z, Activity (Bq), InLayer}
    Ps = [{Start + RelS * (I - 0.5) / N, SLat, SLng, Z0, Mass, false} || I <- lists:seq(1, N)],
    Box = case Field of
              %% the hemisphere: the equator is the edge; longitude wraps
              #{world := #{lats := WLa}} -> {element(1, WLa), element(tuple_size(WLa), WLa), -1.0e9, 1.0e9};
              #{lats := Lats, lons := Lons} ->
                  {element(1, Lats), element(tuple_size(Lats), Lats), element(1, Lons), element(tuple_size(Lons), Lons)}
          end,
    #{spec => Spec, member => Member, ps => Ps, ground => #{}, rand => pq_sde:stream(Seed), frames => [],
      t => T0, left => 0.0, box => Box, last_frame => undefined}.

%% Step the state to ToT (unix s), recording a frame at every 3 h mark on the way.
advance(#{spec := Spec, member := {SpeedF, DirOff}, t := T} = St, ToT, Field) when T < ToT ->
    #{t0 := T0, nuclide := #{half_life_s := Half, vd := Vd, washout := Wash}} = Spec,
    R = DirOff * ?DEG,
    Wind = fun(La, Lo, Tw) ->
        {U0, V0, P, C, _} = radmon_wind:sample(Field, La, Lo, Tw),
        {(U0 * math:cos(R) + V0 * math:sin(R)) * SpeedF,
         (-U0 * math:sin(R) + V0 * math:cos(R)) * SpeedF, P, C}
    end,
    F = fun(Tf, [La, Lo]) ->
        {U, V, _, _} = Wind(La, Lo, Tf),
        [V / ?M_PER_DEG, U / (?M_PER_DEG * max(0.01, math:cos(La * ?DEG)))]
    end,
    Tg = case maps:get(terrain, Spec, true) of
             true -> radmon_terrain:grid();
             false -> undefined                                   %% flat ground, for comparison
         end,
    St1 = steps(St#{terrain => Tg}, T0, ToT, F, Wind, {math:log(2) / Half, Vd, Wash}),
    maps:remove(terrain, St1);
advance(St, _ToT, _Field) -> St.

%% The frames recorded so far, oldest first, and the state without them.
take_frames(#{frames := Fs} = St) -> {lists:reverse(Fs), St#{frames := []}}.

steps(#{t := T} = St, T0, TEnd, F, Wind, Phys) ->
    St1 = case (T - T0) rem ?FRAME_S =:= 0 andalso maps:get(last_frame, St) =/= T of
              true -> frame(St, T0, Wind);
              false -> St
          end,
    case T >= TEnd of
        true -> St1;
        false -> steps(step(St1, F, Wind, Phys), T0, TEnd, F, Wind, Phys)
    end.

step(#{t := T, ps := Ps, ground := G, rand := Rd, left := Left0, box := {LaMin, LaMax, LoMin, LoMax},
       terrain := Tg} = St, F, Wind, {Lambda, Vd, Wash}) ->
    T1 = T + ?DT,
    Sun = radmon_dispersion:sun(T),
    Decay = math:exp(-Lambda * ?DT),
    Sq = math:sqrt(2 * ?KH) / ?M_PER_DEG,                       %% degrees per sqrt(s)
    B = fun(_, [La0, _]) -> [Sq, Sq / max(0.01, math:cos(La0 * ?DEG))] end,
    {Ps1, G1, Rd1, Out} = lists:foldl(fun
        ({Tr, _, _, _, _, _} = P, {Acc, Ga, Ra, O}) when Tr > T1 -> {[P | Acc], Ga, Ra, O};
        ({_, _, _, _, M, _}, {Acc, Ga, Ra, O}) when M =< 0.0 -> {Acc, Ga, Ra, O};
        ({_, La, Lo, _, M, _}, {Acc, Ga, Ra, O})
          when La < LaMin; La > LaMax; Lo < LoMin; Lo > LoMax -> {Acc, Ga, Ra, O + M};
        ({Tr, La, Lo, Z, M, In0}, {Acc, Ga, Ra, O}) ->
            Dt = min(?DT, T1 - max(T, Tr)),
            {[Ny, Nx, Nz], Ra1} = pq_sde:normals(3, Ra),
            [La1, Lo1] = pq_sde:split_step(F, B, float(max(T, Tr)), [La, Lo], float(Dt), [Ny, Nx]),
            Zg0 = radmon_terrain:height(Tg, La, Lo),
            {La2, Lo2w} = terrain_move(Tg, {La, Lo}, {max(-89.0, min(89.0, La1)), Lo1}, Zg0 + Z,
                                       In0 =/= false andalso Z > 0, Wind, max(T, Tr), Sun),
            Lo2 = wrap_lng(Lo2w),
            {U, V, P, C} = Wind(La2, Lo2, T1),
            H = radmon_dispersion:mixing_height(radmon_dispersion:stability(
                    math:sqrt(U * U + V * V), C, radmon_dispersion:elevation(La2, Lo2, Sun))),
            %% aloft: the same altitude above sea level over the new ground (at least 10 m above it)
            Zrel = case In0 of
                       true -> Z;
                       _ -> max(10.0, Zg0 + Z - radmon_terrain:height(Tg, La2, Lo2))
                   end,
            Z1 = case Zrel =< H of
                     true  -> H * 0.5 * (1 + math:erf(Nz / math:sqrt(2)));  %% uniform in the layer
                     false -> Zrel
                 end,
            InLayer = Z1 =< H,
            Keep = (case InLayer of true -> math:exp(-Vd * Dt / H); false -> 1.0 end)
                 * (case Wash of true -> math:exp(-radmon_dispersion:wet_lambda(P) * Dt); false -> 1.0 end),
            M1 = M * math:exp(-Lambda * Dt),
            Dep = M1 * (1 - Keep),
            Ga1 = case Dep > 0.0 of
                      true -> maps:update_with(cell(La2, Lo2), fun(X) -> X + Dep end, Dep, Ga);
                      false -> Ga
                  end,
            {[{Tr, La2, Lo2, Z1, M1 * Keep, InLayer} | Acc], Ga1, Ra1, O}
    end, {[], G, Rd, 0.0}, Ps),
    G2 = maps:map(fun(_, X) -> X * Decay end, G1),
    St#{t := T1, ps := lists:reverse(Ps1), ground := G2, rand := Rd1, left := (Left0 + Out) * Decay}.

%% Air concentration near the ground from the particles inside the layer; the ground as it is.
frame(#{t := T, ps := Ps, ground := G, frames := Fs, left := Left, spec := Spec} = St, _T0, Wind) ->
    Sun = radmon_dispersion:sun(T),
    {Air, Aloft} = lists:foldl(fun
        ({Tr, _, _, _, _, _}, Acc) when Tr > T -> Acc;
        ({_, La, Lo, Z, M, _}, {A, Up}) when M > 0.0 ->
            {U, V, _, C} = Wind(La, Lo, T),
            H = radmon_dispersion:mixing_height(radmon_dispersion:stability(
                    math:sqrt(U * U + V * V), C, radmon_dispersion:elevation(La, Lo, Sun))),
            case Z =< H of
                true ->
                    K = cell(La, Lo),
                    X = M / (cell_area(K) * H),
                    {maps:update_with(K, fun(Y) -> Y + X end, X, A), Up};
                false -> {A, Up + M}
            end;
        (_, Acc) -> Acc
    end, {#{}, 0.0}, Ps),
    Live = [{La, Lo, Z} || {Tr, La, Lo, Z, M, _} <- Ps, Tr =< T, M > 0.0],
    Airborne = lists:sum([M || {Tr, _, _, _, M, _} <- Ps, Tr =< T]),
    St#{last_frame := T,
        frames := [#{t => T, air => Air, ground => G, airborne_bq => Airborne,
                     aloft_bq => Aloft, left_bq => Left,
                     pts => sample(Live, T, Wind, Sun, maps:get(sample, Spec, ?SAMPLE))} | Fs]}.

%% Every n-th live particle, up to Max: {Lat, Lng, 1 inside the mixing layer | 0 aloft}.
sample(Live, T, Wind, Sun, Max) ->
    Step = max(1, length(Live) div Max),
    [begin
         {U, V, _, C} = Wind(La, Lo, T),
         H = radmon_dispersion:mixing_height(radmon_dispersion:stability(
                 math:sqrt(U * U + V * V), C, radmon_dispersion:elevation(La, Lo, Sun))),
         {La, Lo, case Z =< H of true -> 1; false -> 0 end}
     end || {I, {La, Lo, Z}} <- lists:enumerate(Live), (I - 1) rem Step =:= 0].

%% A step's end, given the terrain: in stable air a particle in the layer can't reach ground
%% higher than its altitude + U/N; it is turned along the slope, or held.
terrain_move(undefined, _From, To, _Alt, _InLayer, _Wind, _T, _Sun) -> To;
terrain_move(_Tg, _From, To, _Alt, false, _Wind, _T, _Sun) -> To;
terrain_move(Tg, {La, Lo} = From, {La1, Lo1} = To, Alt, true, Wind, T, Sun) ->
    {U, V, _, C} = Wind(La, Lo, T),
    Sp = math:sqrt(U * U + V * V),
    case radmon_dispersion:stability(Sp, C, radmon_dispersion:elevation(La, Lo, Sun)) of
        Cl when Cl =:= $E; Cl =:= $F ->
            N = case Cl of $E -> 0.012; $F -> 0.02 end,
            Ceiling = Alt + max(0.5, Sp) / N,
            Cos = max(0.01, math:cos(La * ?DEG)),
            Dx = (Lo1 - Lo) * Cos, Dy = La1 - La,                      %% the step, in local degrees
            Turn = fun({A, K}) ->
                R = A * ?DEG,
                {La + K * (Dx * math:sin(R) + Dy * math:cos(R)), Lo + K * (Dx * math:cos(R) - Dy * math:sin(R)) / Cos}
            end,
            Options = [To | [Turn(AK) || AK <- [{45, 0.8}, {-45, 0.8}, {90, 0.6}, {-90, 0.6}]]],
            case [P || {PLa, PLo} = P <- Options, radmon_terrain:height(Tg, PLa, PLo) =< Ceiling] of
                [P | _] -> P;
                [] -> From
            end;
        _ -> To
    end.

wrap_lng(L) when L >= 180.0 -> wrap_lng(L - 360.0);
wrap_lng(L) when L < -180.0 -> wrap_lng(L + 360.0);
wrap_lng(L) -> L.

cell(La, Lo) -> {floor((La - ?LAT0) / ?CELL), floor((Lo - ?LNG0) / ?CELL)}.

cell_center({I, J}) -> {?LAT0 + (I + 0.5) * ?CELL, ?LNG0 + (J + 0.5) * ?CELL}.

cell_area({_, _} = K) ->
    {La, _} = cell_center(K),
    S = ?CELL * ?M_PER_DEG,
    S * S * max(0.01, math:cos(La * ?DEG)).

describe({_Field, Spec, Member, Seed, N, _}) ->
    #{lat => maps:get(lat, Spec), lng => maps:get(lng, Spec), member => Member, seed => Seed,
      particles => N, hours => maps:get(hours, Spec)}.
