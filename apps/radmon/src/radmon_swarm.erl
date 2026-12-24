%%% The eSE run: its realtime clock (one step a minute, simulation time = unix time) and one
%%% cluster manager per region. Points join their region's manager as they start.
-module(radmon_swarm).
-behaviour(gen_server).

-export([start_link/0, region/2, regions/0, start_point/1, stop_point/1, sim_ns/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(STEP_NS, 60_000_000_000).

regions() ->
    [<<"north">>, <<"west">>, <<"central">>, <<"east">>,
     <<"iberia">>, <<"central-med">>, <<"balkans">>, <<"east-med">>,
     <<"north-africa">>, <<"middle-east">>, <<"west-asia">>].

region(_, Lng) when Lng >= 45 -> <<"west-asia">>;        %% Caucasus, Iran, Central Asia
region(Lat, _) when Lat >= 55 -> <<"north">>;
region(Lat, Lng) when Lat < 30 ->
    if Lng < 32 -> <<"north-africa">>; true -> <<"middle-east">> end;
region(Lat, Lng) when Lat >= 44.5 ->
    if Lng < 8 -> <<"west">>; Lng < 20 -> <<"central">>; true -> <<"east">> end;
region(_, Lng) ->
    if Lng < 3 -> <<"iberia">>; Lng < 13 -> <<"central-med">>; Lng < 30 -> <<"balkans">>;
       true -> <<"east-med">> end.

sim_ns() -> maps:get(sim_ns, ese_clock:now()).

start_point(#{id := Id, lat := La, lng := Lo} = P) ->
    Mgr = region(La, Lo),
    {ok, _} = ese:start_entity(P#{sim_ns => sim_ns(), cluster_mgr => Mgr, manager_epoch => 1}),
    ok = gen_server:call(ese_mgr:whereis(Mgr), {add_child, Id}).

stop_point(#{id := Id, lat := La, lng := Lo}) ->
    _ = gen_server:call(ese_mgr:whereis(region(La, Lo)), {remove_child, Id}),
    ok = ese_keeper:quarantine(Id, removed, sim_ns()),
    case ese:whereis(Id) of
        undefined -> ok;
        Pid -> exit(Pid, shutdown)
    end,
    ese:forget(Id).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    ok = radmon_alerts:init(),
    Now = erlang:system_time(nanosecond),
    {ok, _} = ese_run:start_clock(#{run_id => <<"radmon">>, mode => realtime, step_ns => ?STEP_NS,
                                    start_ns => Now - Now rem ?STEP_NS,
                                    reference_epoch_utc => <<"1970-01-01T00:00:00Z">>}),
    [{ok, _} = ese_mgr_sup:start_mgr(#{id => R, level => cluster, parent => undefined,
                                       children => [], child_kind => entity, epoch => 1})
     || R <- regions()],
    ok = ese_clock:run(),
    {ok, #{}}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
