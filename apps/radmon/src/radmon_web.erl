%%% HTTP: the JSON API and the embeddable map.
%%%
%%%   GET  /                        the full map
%%%   GET  /embed.html?…            the map for an iframe (TechUpgrade tenant, Averato messenger)
%%%   GET  /embed.js                drop-in loader: <div data-radmon …></div><script src=…/embed.js>
%%%   GET  /api/health
%%%   GET  /api/sources             each source's last poll
%%%   GET  /api/stations            current readings, baseline, excess, level
%%%   GET  /api/wind?t=UNIX         the wind grid at the nearest forecast hour
%%%   GET  /api/plume               the current plume sources and model run
%%%   GET  /api/points              the selected points
%%%   POST /api/points              {"name","lat","lng"}            (admin token)
%%%   DELETE /api/points/:id                                          (admin token)
%%%   GET  /api/forecasts           every point's forecast
%%%   GET  /api/forecasts/:id       one point's forecast
%%%   GET  /api/alerts              alerts that still hold: the point's forecast is "low" or above now
%%%   GET  /api/alerts/history      the latest 200 published alerts, as published
%%%   GET  /api/nuclides            nuclides a simulation can release
%%%   POST /api/simulations         {"lat","lng","nuclide","activity_bq","release_hours","height_m","hours"}
%%%   GET  /api/simulations[/:id]   runs, or one run's summary and per-point series
%%%   GET  /api/simulations/:id/frames/:k   cells [lat, lng, µSv/h, Bq/m3, Bq/m2] and particles
%%%                                 [lat, lng, 1 near the ground | 0 aloft], every 3 h, up to 30 days
%%%   GET  /api/simulations/:id/particles   every frame's particles at once (playback)
-module(radmon_web).

-export([start/0, stop/0]).

start() ->
    Routes = [
        {"/", cowboy_static, {priv_file, radmon, "www/map.html"}},
        {"/embed.html", cowboy_static, {priv_file, radmon, "www/map.html"}},
        {"/api/[...]", radmon_h_api, #{}},
        {"/[...]", cowboy_static, {priv_dir, radmon, "www"}}
    ],
    Dispatch = cowboy_router:compile([{'_', Routes}]),
    Port = radmon_config:http_port(),
    {ok, _} = cowboy:start_clear(radmon_http, [{port, Port}],
                                 #{env => #{dispatch => Dispatch},
                                   middlewares => [cowboy_router, radmon_h_headers,
                                                   cowboy_handler]}),
    logger:info("[web] listening on :~b", [Port]),
    ok.

stop() -> cowboy:stop_listener(radmon_http).
