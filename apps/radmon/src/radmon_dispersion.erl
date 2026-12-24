%%% Screening-level transport of a near-ground radioactivity excess: Lagrangian puffs on
%%% the forecast wind, Gaussian spread, depletion. Not a regulatory dispersion model:
%%% no source term or nuclide is known, only what stations measure.
%%%
%%% A station with an excess E (µSv/h above its baseline) is read as sitting inside a
%%% near-ground cloud of horizontal size σy0 and depth σz0. A puff leaves it and travels;
%%% the dose-rate excess it carries scales with its concentration:
%%%
%%%   E(t) = E · (σy0² σz0) / (σy(t)² σz(t)) · exp(−∫λ dt) · exp(−r² / 2σy(t)²)
%%%
%%%   σy growth: max(Pasquill-Gifford σy(x), 0.5 m/s × age)   (PG near field, Heffter far field)
%%%   σz growth: Pasquill-Gifford σz(x), capped by the deepest mixing layer met so far
%%%   λ        : 1/τ_depletion + wet scavenging 8.4e-5 · P^0.79 s⁻¹ (P in mm/h; the NAME
%%%              large-scale rain coefficients)
%%%   stability: Turner's classes from wind speed, cloud cover and solar elevation
%%%
%%% Transport: one ODE per puff, integrated hour by hour with PQCF's adaptive Dormand-Prince
%%% 5(4) (pq_integrators:dopri5, its tableau checked in Lean). The state is
%%%   Y = [lat °, lng °, path length km, ∫λ dt]
%%%   dY/dt = [V / 111 195, U / (111 195 cos lat), |W| / 1000, 1/τ_depletion + λ_wet(P)]
%%% on the forecast wind W = (U, V), per ensemble member (wind speed scaled and direction
%%% turned, as in Osiris's back-trajectory ensemble). Hours are the integration segments
%%% because the forecast is linear in time between them.
-module(radmon_dispersion).

-export([ensemble/0, track/6, stability/3, solar_elevation/3, elevation/3, sun/1,
         mixing_height/1, wet_lambda/1, pg_sigmas/2, rain_bump/1]).

-define(M_PER_DEG, 111_195.0).
-define(DEG, 0.017453292519943295).
-define(HEFFTER, 0.5).   %% m/s, long-range horizontal growth

%% {speed factor, direction offset °}
ensemble() -> [{1.0, 0.0}, {0.85, 0.0}, {1.15, 0.0}, {1.0, 15.0}, {1.0, -15.0}].

%% Track one puff released at {Lat, Lng} at T0 until TEnd. Returns, at every whole hour
%% after T0 (T0 included), {T, Lat, Lng, SigmaY_m, Factor} with Factor the centre
%% concentration relative to release (dilution × depletion).
track(Field, {Lat, Lng}, T0, TEnd, {SpeedF, DirOff}, Opts) ->
    Sy0 = maps:get(sigma_y0, Opts),
    Sz0 = maps:get(sigma_z0, Opts),
    InvTau = 1 / (maps:get(depletion_tau_h, Opts) * 3600),
    R = DirOff * ?DEG,
    Wind = fun(La, Lo, T) ->
        {U0, V0, P, C, _} = radmon_wind:sample(Field, La, Lo, T),
        {(U0 * math:cos(R) + V0 * math:sin(R)) * SpeedF,
         (-U0 * math:sin(R) + V0 * math:cos(R)) * SpeedF, P, C}
    end,
    F = fun(T, [La, Lo, _X, _L]) ->
        {U, V, P, _} = Wind(La, Lo, T),
        [V / ?M_PER_DEG, U / (?M_PER_DEG * max(0.01, math:cos(La * ?DEG))),
         math:sqrt(U * U + V * V) / 1000, InvTau + wet_lambda(P)]
    end,
    hours(F, Wind, T0, T0, TEnd, [Lat, Lng, 0.0, 0.0], {0.0, 0.0, 0.0}, {Sy0, Sz0},
          [{T0, Lat, Lng, Sy0, 1.0}]).

hours(_F, _W, _T0, T, TEnd, _Y, _G, _S0, Acc) when T >= TEnd -> lists:reverse(Acc);
hours(F, Wind, T0, T, TEnd, Y, {Gy, Gz, Hm}, {Sy0, Sz0} = S0, Acc) ->
    T1 = T + 3600,
    {ok, [La, Lo, X, L] = Y1, _} =
        pq_integrators:dopri5(F, float(T), Y, float(T1), #{rtol => 1.0e-6, atol => 1.0e-7, h0 => 900.0}),
    {U, V, _, Cl} = Wind(La, Lo, T1),
    Class = stability(math:sqrt(U * U + V * V), Cl, solar_elevation(La, Lo, T1)),
    Hm1 = max(Hm, mixing_height(Class)),
    {PgY, PgZ} = pg_sigmas(X, Class),
    Gy1 = max(Gy, max(PgY * 1000, ?HEFFTER * (T1 - T0))),
    Gz1 = max(Gz, PgZ * 1000),
    Sy = math:sqrt(Sy0 * Sy0 + Gy1 * Gy1),
    Sz = max(Sz0, min(Hm1, math:sqrt(Sz0 * Sz0 + Gz1 * Gz1))),
    Fac = (Sy0 * Sy0 * Sz0) / (Sy * Sy * Sz) * math:exp(-L),
    hours(F, Wind, T0, T1, TEnd, Y1, {Gy1, Gz1, Hm1}, S0, [{T1, La, Lo, Sy, Fac} | Acc]).

%% Turner / Pasquill stability class from 10 m-ish wind speed (m/s), cloud cover (%),
%% solar elevation (°).
stability(_U, Cloud, _Elev) when Cloud >= 90 -> $D;
stability(U, Cloud, Elev) when Elev > 0 ->
    Insolation = if Elev > 60, Cloud < 50 -> strong;
                    Elev > 35, Cloud < 70 -> moderate;
                    true                  -> slight
                 end,
    day(U, Insolation);
stability(U, Cloud, _) when Cloud >= 50 ->
    if U < 3 -> $E; true -> $D end;
stability(U, _, _) ->
    if U < 3 -> $F; U < 5 -> $E; true -> $D end.

day(U, strong)   when U < 3 -> $A;
day(U, strong)   when U < 5 -> $B;
day(_, strong)              -> $C;
day(U, moderate) when U < 2 -> $A;
day(U, moderate) when U < 5 -> $B;
day(U, moderate) when U < 6 -> $C;
day(_, moderate)            -> $D;
day(U, slight)   when U < 2 -> $B;
day(U, slight)   when U < 5 -> $C;
day(_, slight)              -> $D.

mixing_height($A) -> 1600.0;
mixing_height($B) -> 1200.0;
mixing_height($C) -> 1000.0;
mixing_height($D) -> 800.0;
mixing_height($E) -> 400.0;
mixing_height($F) -> 250.0.

wet_lambda(P) when P > 0.0 -> 8.4e-5 * math:pow(P, 0.79);
wet_lambda(_) -> 0.0.

%% Pasquill-Gifford power laws, x in km → σ in km (coefficients from Osiris).
pg_sigmas(X, Class) ->
    {Ky, Py, Kz, Pz} = case Class of
        $A -> {0.22, 0.894, 0.20,  0.913};
        $B -> {0.16, 0.894, 0.12,  0.893};
        $C -> {0.11, 0.894, 0.08,  0.917};
        $D -> {0.08, 0.894, 0.06,  0.854};
        $E -> {0.06, 0.894, 0.03,  0.814};
        $F -> {0.04, 0.894, 0.016, 0.779}
    end,
    Xk = max(0.001, X),
    {Ky * math:pow(Xk, Py), Kz * math:pow(Xk, Pz)}.

%% Rain washes radon progeny down: a natural dose-rate rise of a few tens of nSv/h.
%% Empirical, capped; coefficients in the model config.
rain_bump(P) when P > 0.0 ->
    min(radmon_config:model(rain_bump_max), radmon_config:model(rain_bump_k) * math:sqrt(P));
rain_bump(_) -> 0.0.

solar_elevation(Lat, Lng, UnixS) -> elevation(Lat, Lng, sun(UnixS)).

%% The sun's declination and the UTC hour at a time, computed once for many places
%% (a simulation step evaluates thousands of particles at the same time).
sun(UnixS) ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:system_time_to_universal_time(UnixS, second),
    Doy = calendar:date_to_gregorian_days(Y, Mo, D) - calendar:date_to_gregorian_days(Y, 1, 1) + 1,
    {-23.44 * math:cos(2 * math:pi() / 365 * (Doy + 10)) * ?DEG, H + Mi / 60 + S / 3600}.

elevation(Lat, Lng, {Decl, UtcHour}) ->
    HA = (UtcHour + Lng / 15 - 12) * 15 * ?DEG,
    Phi = Lat * ?DEG,
    SinE = math:sin(Phi) * math:sin(Decl) + math:cos(Phi) * math:cos(Decl) * math:cos(HA),
    math:asin(max(-1.0, min(1.0, SinE))) / ?DEG.
