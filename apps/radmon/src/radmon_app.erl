-module(radmon_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) ->
    ok = filelib:ensure_path(radmon_config:data_dir()),
    %% PQCF is used as a library (integrator, task executor): its application only loads,
    %% since starting it requires the Rust NIF, which these modules do not use.
    _ = application:load(pq),
    ok = pq_task:allow(radmon_plume_task),
    ok = pq_task:allow(radmon_sim_task),
    {ok, Sup} = radmon_sup:start_link(),
    ok = radmon_web:start(),
    {ok, Sup}.

stop(_State) ->
    radmon_web:stop().
