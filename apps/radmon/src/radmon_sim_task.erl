%%% A release simulation's work for one ensemble member and one batch of particles, as a PQCF
%%% task (pq_task): plain data in, its frames out, the same on any node.
%%%
%%% Lagrangian particles, 30-minute steps:
%%%   transport   pq_integrators:rk4 of d(lat, lng)/dt = (V, U / cos lat) / 111 195 m on the
%%%               member's forecast wind (speed scaled, direction turned)
%%%   turbulence  a horizontal random walk, K_h = 10^4 m^2/s (σ = sqrt(2 K_h dt) per step)
%%%   vertical    a particle inside the mixing layer is well mixed in it (a new height each
%%%               step); one above it stays aloft, out of reach of the ground, until the
%%%               layer grows to it. Layer depth from the stability class (radmon_dispersion)
%%%   losses      decay e^(-λ dt); inside the layer, dry deposition 1 - e^(-v_d dt / H);
%%%               under rain, washout 1 - e^(-Λ(P) dt); deposited activity goes to the ground
%%%               cell under the particle and decays there
%%% Release: the particles leave the source evenly over the release duration, each carrying
%%% Q / particles-per-member, starting at the release height.
%%%
%%% Frames every 3 h on a 0.5° grid: ground-level air concentration (Bq/m^3, the activity of
%%% the particles in the layer over the cell's area × layer depth) and ground deposition
%%% (Bq/m^2). The random walk is seeded from the task, so a task always gives the same result.
-module(radmon_sim_task).
-behaviour(pq_task).

-export([run/2, describe/1, cell/2, cell_center/1, cell_area/1]).

-define(DT, 1800).
-define(FRAME_S, (3 * 3600)).
-define(KH, 1.0e4).
-define(M_PER_DEG, 111_195.0).
-define(DEG, 0.017453292519943295).
-define(CELL, 0.5).
-define(LAT0, 12.0).
-define(LNG0, -30.0).

run({Field, Spec, {SpeedF, DirOff}, Seed, N, PerMember}, _Ctx) ->
    #{lat := SLat, lng := SLng, t0 := T0, hours := Hours, release_s := RelS,
      height_m := Z0, activity_bq := Q, nuclide := Nu} = Spec,
    #{half_life_s := Half, vd := Vd, washout := Wash} = Nu,
    Lambda = math:log(2) / Half,
    R = DirOff * ?DEG,
    Wind = fun(La, Lo, T) ->
        {U0, V0, P, C, _} = radmon_wind:sample(Field, La, Lo, T),
        {(U0 * math:cos(R) + V0 * math:sin(R)) * SpeedF,
         (-U0 * math:sin(R) + V0 * math:cos(R)) * SpeedF, P, C}
    end,
    F = fun(T, [La, Lo]) ->
        {U, V, _, _} = Wind(La, Lo, T),
        [V / ?M_PER_DEG, U / (?M_PER_DEG * max(0.01, math:cos(La * ?DEG)))]
    end,
    Rand0 = rand:seed_s(exsss, Seed),
    Mass = Q / PerMember,
    %% particle: {ReleaseT, Lat, Lng, Z, Activity (Bq), Released}
    Ps = [{T0 + RelS * (I - 0.5) / N, SLat, SLng, Z0, Mass, false} || I <- lists:seq(1, N)],
    TEnd = T0 + Hours * 3600,
    St = #{ps => Ps, ground => #{}, rand => Rand0, frames => [], t => T0},
    #{frames := Frames} = steps(St, T0, TEnd, F, Wind, {Lambda, Vd, Wash}),
    lists:reverse(Frames).

steps(#{t := T} = St, T0, TEnd, F, Wind, Phys) ->
    St1 = case (T - T0) rem ?FRAME_S of
              0 -> frame(St, T0, Wind);
              _ -> St
          end,
    case T >= TEnd of
        true -> St1;
        false -> steps(step(St1, F, Wind, Phys), T0, TEnd, F, Wind, Phys)
    end.

step(#{t := T, ps := Ps, ground := G, rand := Rd} = St, F, Wind, {Lambda, Vd, Wash}) ->
    T1 = T + ?DT,
    Sun = radmon_dispersion:sun(T),
    Decay = math:exp(-Lambda * ?DT),
    Sigma = math:sqrt(2 * ?KH * ?DT),
    {Ps1, G1, Rd1} = lists:foldl(fun
        ({Tr, _, _, _, _, _} = P, {Acc, Ga, Ra}) when Tr > T1 -> {[P | Acc], Ga, Ra};
        ({_, _, _, _, M, _}, {Acc, Ga, Ra}) when M =< 0.0 -> {Acc, Ga, Ra};
        ({Tr, La, Lo, Z, M, _}, {Acc, Ga, Ra}) ->
            Dt = min(?DT, T1 - max(T, Tr)),
            [La1, Lo1] = pq_integrators:rk4(F, float(max(T, Tr)), [La, Lo], float(Dt)),
            {Nx, Ra1} = rand:normal_s(Ra),
            {Ny, Ra2} = rand:normal_s(Ra1),
            La2 = max(-89.0, min(89.0, La1 + Ny * Sigma / ?M_PER_DEG)),
            Lo2 = Lo1 + Nx * Sigma / (?M_PER_DEG * max(0.01, math:cos(La2 * ?DEG))),
            {U, V, P, C} = Wind(La2, Lo2, T1),
            H = radmon_dispersion:mixing_height(radmon_dispersion:stability(
                    math:sqrt(U * U + V * V), C, radmon_dispersion:elevation(La2, Lo2, Sun))),
            {Z1, Ra3} = case Z =< H of
                            true  -> {Uz, R3} = rand:uniform_s(Ra2), {Uz * H, R3};
                            false -> {Z, Ra2}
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
            {[{Tr, La2, Lo2, Z1, M1 * Keep, InLayer} | Acc], Ga1, Ra3}
    end, {[], G, Rd}, Ps),
    G2 = maps:map(fun(_, X) -> X * Decay end, G1),
    St#{t := T1, ps := lists:reverse(Ps1), ground := G2, rand := Rd1}.

%% Air concentration near the ground from the particles inside the layer; the ground as it is.
frame(#{t := T, ps := Ps, ground := G, frames := Fs} = St, _T0, Wind) ->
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
    Airborne = lists:sum([M || {Tr, _, _, _, M, _} <- Ps, Tr =< T]),
    St#{frames := [#{t => T, air => Air, ground => G, airborne_bq => Airborne,
                     aloft_bq => Aloft} | Fs]}.

cell(La, Lo) -> {floor((La - ?LAT0) / ?CELL), floor((Lo - ?LNG0) / ?CELL)}.

cell_center({I, J}) -> {?LAT0 + (I + 0.5) * ?CELL, ?LNG0 + (J + 0.5) * ?CELL}.

cell_area({_, _} = K) ->
    {La, _} = cell_center(K),
    S = ?CELL * ?M_PER_DEG,
    S * S * max(0.01, math:cos(La * ?DEG)).

describe({_Field, Spec, Member, Seed, N, _}) ->
    #{lat => maps:get(lat, Spec), lng => maps:get(lng, Spec), member => Member, seed => Seed,
      particles => N, hours => maps:get(hours, Spec)}.
