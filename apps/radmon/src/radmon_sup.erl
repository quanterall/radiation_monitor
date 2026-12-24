%%% Supervision tree
%%%
%%%   radmon_sup (rest_for_one)
%%%     radmon_stations        station ingestion, baselines, excess
%%%     radmon_wind            Open-Meteo hourly wind/precipitation forecast
%%%     radmon_plume           puff tracks from elevated stations, per ensemble member
%%%     radmon_sims            release simulations (what-if sources), run as PQCF tasks
%%%     ese_sup                eSE: owners, partitions, steppers, Safety Validator, managers
%%%     radmon_swarm           eSE's realtime clock and the regional cluster managers
%%%     radmon_points          the selected points (dets), one eSE entity each
-module(radmon_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    [application:set_env(ese, K, V) || {K, V} <- [{entity, radmon_point_entity},
                                                  {safety_rules, radmon_alert_rules},
                                                  {partitions, 8}, {metrics, false}]],
    Children = [
        worker(radmon_stations),
        worker(radmon_wind),
        worker(radmon_plume),
        worker(radmon_sims),
        #{id => ese_sup, start => {ese_sup, start_link, []}, type => supervisor},
        worker(radmon_swarm),
        worker(radmon_points)
    ],
    {ok, {#{strategy => rest_for_one, intensity => 10, period => 60}, Children}}.

worker(M) -> #{id => M, start => {M, start_link, []}}.
