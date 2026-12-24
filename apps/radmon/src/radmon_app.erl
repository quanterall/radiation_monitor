-module(radmon_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) ->
    ok = filelib:ensure_path(radmon_config:data_dir()),
    ok = pq_task:allow(radmon_plume_task),
    ok = pq_task:allow(radmon_sim_task),
    ok = radmon_terrain:load(),
    {ok, Sup} = radmon_sup:start_link(),
    ok = radmon_web:start(),
    {ok, Sup}.

stop(_State) ->
    radmon_web:stop().
