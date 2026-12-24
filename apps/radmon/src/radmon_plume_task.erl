%%% One plume task for PQCF's executors (pq_task): every hourly puff of one source station
%%% under one ensemble member. Args are plain data and the result a pure function of them.
-module(radmon_plume_task).
-behaviour(pq_task).

-export([run/2, describe/1]).

run({Field, Member, {Si, #{lat := La, lng := Lo, excess := E}}, T0, H, TauSrc, Opts}, _Ctx) ->
    TEnd = T0 + H * 3600,
    [{(T - T0) div 3600, {Si, PLa, PLo, Sy, E * math:exp(-K / TauSrc) * F}}
     || K <- lists:seq(0, max(0, H - 1)),
        {T, PLa, PLo, Sy, F} <- radmon_dispersion:track(Field, {La, Lo}, T0 + K * 3600, TEnd,
                                                         Member, Opts)].

describe({_Field, Member, {Si, #{id := Id}}, T0, H, _, _}) ->
    #{member => Member, source_index => Si, station => Id, t0 => T0, horizon_h => H}.
