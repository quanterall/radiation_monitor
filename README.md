# Radiation Monitor

Radiation monitoring, 48-hour dose-rate prediction and release simulation for Europe, the Mediterranean and the
nearest parts of Africa and Asia, with winds over the whole Northern Hemisphere.
Erlang/OTP 27, one OTP application (`radmon`), on Quanterall's stack:
- **PQCF** (`pq`): trajectories by `pq_integrators:dopri5`, particle transport and turbulence by `pq_sde:split_step`
  with its seeded normal stream, and the plume work as `pq_task`s through `pq_rexec`, on this node or spread over
  others (`plume_exec`). It runs without the Rust NIF, which these modules don't use.
- **eagent-swarm-engine** (`ese` v0.7.0): one light owner per prediction point, stepped by eSE's realtime clock;
  regional cluster managers; alerts as actuations decided by eSE's Safety Validator; and, on a node of its own,
  release simulations with one entity per source.
- **cowboy** for HTTP, **Leaflet** (self-hosted) for the map.

**This is a non-commercial project, under the terms of the
[Charter of the FVLLMP federation](https://github.com/quanterall/fvllmp/blob/main/docs/charter/CHARTER.md)**:
peaceful, non-military use only, and no work meant to harm people, other living beings or the environment.

## What it does

1. **Collects dose rates** from public sources, each polled on its own interval:
   - official: BfS ODL (Germany, ~1,570 stations, hourly), ASNR Téléray (France, ~420, 10 min), STUK via FMI open
     data (Finland, ~240, 10 min)
   - citizen: Safecast real-time sensors (~90 in the region, most in Ukraine; CPM / 334), Radmon.org (implausible
     readings dropped)
   - EURDEP is not used: its data can't be reused without the providers' written agreement.
2. **Learns each station's baseline:** the median of its history, kept in the data volume so a restart needs no
   new warm-up, and flags any **excess** above the baseline's noise.
3. **Fetches the weather** from Open-Meteo on two grids:
   - Europe at 3° (748 points), hourly, 11 days, every 6 h
   - the Northern Hemisphere at 6° (960 points), hourly, 16 days, every 12 h, continued to ~30 days by ECMWF's
     extended-range forecast (EC46 ensemble mean, 6-hourly, daily; its 10 m wind scaled to the forecast's
     transport strength on the days both cover)

   Wind (mean of 10 m and 850 hPa), rain, cloud cover and temperature. A place uses Europe's grid inside it,
   blended into the hemisphere's over Europe's outer 3°; longitude wraps at the date line. About 7,300 Open-Meteo
   calls a day (free tier: 10,000); every part is saved and reused on restart.
4. **Predicts, for each selected point (an eSE entity):** baseline + rain washout (radon progeny) + plume. The plume
   is carried by Lagrangian puffs on the forecast wind, released from stations whose excess is official or
   corroborated, on a 5-member wind ensemble (mean and min–max band).
5. **Alerts through eSE:** a point whose forecast reaches "low" or above, or that a plume reaches, becomes degraded.
   Its procedure `alert-on-forecast` proposes `publish_alert` when the level rises, and eSE's Safety Validator
   decides it with `radmon_alert_rules`: a minimum level, no repeat at the same or a lower level within 6 h. When
   the forecast falls, the point is re-armed, so a later rise alerts again.
6. **Shows it on a map:** stations coloured by dose rate, animated wind (by speed or temperature, Europe or the
   whole hemisphere), forecast points, satellite or street basemaps, full screen; embeddable in any page.

The models are screening-level and documented in `radmon_dispersion.erl` and `radmon_sim_task.erl`. They are not
regulatory dispersion models.

## Release simulations

"Simulate release" on the map follows one or up to 50 hypothetical sources for up to 30 days.

1. **Sources:** click the map to add a source, click one to remove it; nuclide (Cs-137 with Ba-137m, Cs-134, I-131,
   Co-60, Xe-133), activity per source, release duration and height. Through the API each source can have its own
   nuclide, activity, height and start delay.
2. **Physics:** 20,000 particles on 5 wind variants, moved by `pq_sde` steps on the forecast wind, with radioactive
   decay, dry deposition and rain washout. A particle crossing the domain's edge (the equator, with the hemisphere
   grid) leaves, and its activity is counted. Dose from air and ground with each nuclide's coefficients (US EPA
   Federal Guidance Report 12).
3. **Terrain:** NOAA ETOPO1 at 0.1° over the region and 0.25° over the hemisphere, fetched once. Heights are counted
   above the ground. In stable air (Pasquill classes E, F) a particle near the ground can climb only about U/N, so a
   ridge higher than that turns it along the slope or holds it; particles aloft keep their altitude above sea level,
   so mountains reach up to them. It can be switched off per run, for comparison.
4. **Engine:** each run starts an eSE node of its own (`radmon_sim_node`, an OTP peer over standard I/O). One entity
   (`radmon_src_entity`) per source and wind variant owns its particles; eSE's clock steps them all 3 hours at a time
   in parallel partitions, with a barrier per step, and a cluster manager adds up the totals. A single source falls
   back to PQCF tasks if the node can't start. A 10-day run takes about 1 minute, a 30-day run about 5.
5. **Progress:** a banner at the top of the map and a bar in the panel show the phase, the simulated day and the
   share done.
6. **Playback:** every 3 hours the map shows the particles (near the ground or aloft), the added dose rate or the
   deposition, with the wind animation at the same moment. A player bar plays the first 3, 10 or 30 days (or the
   whole run) in 5, 10, 20 or 40 seconds; closing the panel keeps the simulation on the map. Frames after the
   forecast's end run on EC46 and are marked as far less certain.
7. **Storage:** finished runs are saved in the data volume (the last 10), survive restarts, and open from a link
   (`?sim=<id>`).

## Run

```sh
rebar3 compile
RADMON_ADMIN_TOKEN=secret rebar3 shell          # or: rebar3 release
open http://localhost:8090/
rebar3 eunit
```

To fetch Quanterall's GitHub dependencies from a private mirror instead, wrap rebar3 in `scripts/git-mirror.sh`
(`GIT_MIRROR`, `GIT_TOKEN_FILE`): the token reaches git through the environment only.

## Docker (nginx + backend)

```sh
cp .env.example .env        # set RADMON_ADMIN_TOKEN
docker compose up -d --build
open http://<host>:8110/    # the map; /embed.html, /embed.js, /api/... behind the same nginx
```

- `web` (nginx) serves the map and the embed loader as static files and proxies `/api/` to `backend`. It is the
  only published port (`RADMON_HTTP_PORT`, default 8110).
- `backend` is the Erlang release. It isn't published, and its data (station history, weather, terrain, points,
  simulations) lives in the `radmon-data` volume.
- With `GIT_MIRROR` set, the build reads the mirror's token as a BuildKit secret (`git_token`, from
  `GIT_TOKEN_FILE`), only for fetching dependencies: it is in no layer of the image.
- `RADMON_SUBNET` sets the stack's Docker subnet, for hosts whose default address pools are exhausted.
- Basemaps: NASA Blue Marble and VIIRS imagery (default) or OpenStreetMap's standard tiles, which are for light use;
  pass your own tile server in production with `?tiles=https://…/{z}/{x}/{y}.png`.

## Embedding

The map embeds in any page with an iframe of `/embed.html` or the `embed.js` loader, and its data is a public JSON
API: see [docs/embedding.md](docs/embedding.md).

## API

| | |
|---|---|
| `GET /api/health`, `/api/sources` | status |
| `GET /api/stations` | readings, baseline, excess, level |
| `GET /api/wind?t=UNIX[&scope=world]` | wind grid at the nearest forecast hour: Europe, or the Northern Hemisphere |
| `GET /api/plume` | current plume sources and model run |
| `GET /api/points`, `POST /api/points` `{"name","lat","lng"}`, `DELETE /api/points/:id` | the selected points (writes need `Authorization: Bearer $RADMON_ADMIN_TOKEN`) |
| `GET /api/forecasts`, `/api/forecasts/:id` | hourly `mean/min/max/base/rain/plume`, `peak`, `affected_by` |
| `GET /api/alerts` | alerts that still hold, with the forecast's level and peak of now |
| `GET /api/alerts/history` | the latest 200 alerts published through eSE's Safety Validator, as published |
| `GET /api/regions` | each regional eSE cluster manager's latest aggregate and incident |
| `GET /api/nuclides` | nuclides a simulation can release |
| `POST /api/simulations` | start a run: `lat`, `lng` or `sources`, `nuclide`, `activity_bq`, `release_hours`, `height_m`, `hours`, `terrain` |
| `GET /api/simulations`, `/api/simulations/:id` | runs; one run's progress, frame totals, per-point series |
| `GET /api/simulations/:id/frames/:k`, `/api/simulations/:id/particles` | cells and particles every 3 h; every frame's particles at once |

## Layout

```
radmon_sup (rest_for_one)
  radmon_stations       sources → baselines, excess, plume sources
  radmon_wind           Open-Meteo weather: Europe + hemisphere + EC46 (persistent_term)
  radmon_plume          a PQCF task per (ensemble member, source) → puff tracks (ETS)
  radmon_sims           release simulations: validation, runs, progress, storage
  ese_sup               eSE: owners in partitions, steppers, Safety Validator shards, managers
  radmon_swarm          eSE realtime clock + regional cluster managers; alert log
  radmon_points         selected points (dets) → ese:start_entity, one radmon_point_entity each
radmon_sim_node         a run's eSE node (OTP peer): radmon_src_entity per source and wind variant
radmon_sim_task         particle physics: new / advance / take_frames (pq_sde, terrain, deposition)
radmon_terrain          NOAA ETOPO1 grids
radmon_dispersion       stability, σ growth, depletion; puff trajectories by pq_integrators:dopri5
radmon_nuclides         nuclides and their FGR-12 dose coefficients
radmon_forecast         a point's forecast (pure)
radmon_point_entity, radmon_alert_rules, radmon_src_entity, radmon_src_rules   eSE domains
radmon_web / radmon_h_api / radmon_h_headers   cowboy
```

## Data sources and licences

| Source | Use | Licence |
|---|---|---|
| BfS ODL (Germany) | dose rates | Open data (BfS) |
| ASNR Téléray (France) | dose rates | Licence Ouverte 2.0 |
| STUK via FMI open data (Finland) | dose rates | CC BY 4.0 |
| Safecast | dose rates | CC0 |
| Radmon.org | dose rates | public data, citizen network |
| Open-Meteo, ECMWF EC46 via Open-Meteo | weather | CC BY 4.0 (Open-Meteo) |
| NOAA ETOPO1 | terrain | free to use and redistribute |
| NASA GIBS (Blue Marble, VIIRS) | basemap imagery | public domain |
| OpenStreetMap | basemap tiles | ODbL |
| US EPA Federal Guidance Report 12 | dose coefficients | public domain |
| Leaflet 1.9.4 | map library (vendored) | BSD 2-Clause |

## Still to do

- **Spreading work over several nodes:** set `plume_exec` to `{nodes, [...]}`, with
  `{pq, [{task_modules, [radmon_plume_task, radmon_sim_task]}]}` on each node; run the simulation node on another
  machine.
- **eagent owners:** eSE's `agent` setting, so a regional manager or point gets an eagent that analyses its
  incidents. Right now incidents use eSE's no-model path, `incident_rules/1`.
- **Durable eSE store:** set `store_dir` so owners' state, including the last alert per point, survives restarts.
- **More sources:** other national networks with licences that allow reuse.
- **Notifications:** push `radmon_alerts:publish/3` to messengers and webhooks.
- **Finer wind near the source** and **plume rise** for releases with heat.

## Licence

Apache License 2.0 ([LICENSE](LICENSE)); see [NOTICE](NOTICE) for the bundled Leaflet and the test data.
Copyright 2026 Quanterall.

The project is non-commercial and is run under the terms of the
[Charter of the FVLLMP federation](https://github.com/quanterall/fvllmp/blob/main/docs/charter/CHARTER.md).
