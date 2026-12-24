%%% Nuclides a release simulation can carry.
%%%
%%% Dose coefficients: effective dose, US EPA Federal Guidance Report No. 12 (EPA 402-R-93-081,
%%% Eckerman & Ryman 1993): Table III.1 air submersion, Sv per (Bq s m^-3); Table III.3
%%% contaminated ground surface, Sv per (Bq s m^-2). Cs-137 carries its daughter Ba-137m in
%%% equilibrium (branching 0.946, FGR-12): its gamma dose is almost all Ba-137m's.
%%% Half-lives as in FGR-12.
%%%
%%% Deposition is a model assumption, not data: aerosol-bound nuclides (Cs, Co) dry-deposit
%%% at 1 mm/s, iodine (a mix of elemental and particulate) at 5 mm/s, noble gases not at all;
%%% all but noble gases are washed out by rain (radmon_dispersion:wet_lambda/1).
-module(radmon_nuclides).

-export([all/0, get/1]).

-define(Y, 365.25 * 86400).
-define(D, 86400).

all() ->
    [#{id => <<"cs137">>, name => <<"Cs-137 (with Ba-137m)">>, half_life_s => 30.0 * ?Y,
       dcf_air => 7.74e-18 + 0.946 * 2.88e-14, dcf_ground => 2.85e-19 + 0.946 * 5.86e-16,
       vd => 0.001, washout => true},
     #{id => <<"cs134">>, name => <<"Cs-134">>, half_life_s => 2.062 * ?Y,
       dcf_air => 7.57e-14, dcf_ground => 1.52e-15, vd => 0.001, washout => true},
     #{id => <<"i131">>, name => <<"I-131">>, half_life_s => 8.04 * ?D,
       dcf_air => 1.82e-14, dcf_ground => 3.76e-16, vd => 0.005, washout => true},
     #{id => <<"co60">>, name => <<"Co-60">>, half_life_s => 5.271 * ?Y,
       dcf_air => 1.26e-13, dcf_ground => 2.35e-15, vd => 0.001, washout => true},
     #{id => <<"xe133">>, name => <<"Xe-133 (noble gas)">>, half_life_s => 5.245 * ?D,
       dcf_air => 1.56e-15, dcf_ground => 0.0, vd => 0.0, washout => false}].

get(Id) ->
    case [N || N = #{id := I} <- all(), I =:= Id] of
        [N] -> {ok, N};
        []  -> {error, unknown_nuclide}
    end.
