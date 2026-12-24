# Radiation Monitor

Radiation monitoring and 48-hour dose-rate prediction for selected points across Europe, the Mediterranean and the nearest parts of Africa and Asia (12–75°N, 30°W–70°E).
Erlang/OTP 27, one OTP application (`radmon`), on Quanterall's stack:
- **PQCF** (`pq`, from the team's Gitea `team/pqcf`, pinned): trajectories by `pq_integrators:dopri5`, particle transport and turbulence by `pq_sde:split_step` with its seeded normal stream, and the plume and simulation work as `pq_task`s through `pq_rexec`, on this node or spread over others (`plume_exec`). It runs without the Rust NIF, which these modules don't use.
- **eagent-swarm-engine** (`ese` v0.7.0): one light owner per prediction point, stepped by eSE's realtime clock (one step a minute). Points are grouped under regional cluster managers. Alerts are actuations decided by eSE's Safety Validator.
- **cowboy** for HTTP.

## What it does

1. **Collects dose rates** from public sources, each polled on its own interval:
   - official: BfS ODL (Germany, ~1,570 stations, hourly), ASNR Téléray (France, ~420, 10 min, Licence Ouverte 2.0), STUK via FMI open data (Finland, ~240, 10 min, CC BY 4.0)
   - citizen: Safecast real-time sensors (CC0, ~90 in the region, most in Ukraine; CPM / 334), Radmon.org
   - Sensor.Community: its API returned empty results on 2026-12-24; uRADMonitor needs an account
   - Safecast is implemented (`radmon_src_safecast`) but not polled: its API has no European data newer than 2017.
   - EURDEP is excluded. Its public map says its data can't be reused without the providers' written agreement, and all JRC services are down until 3 January. Using it means a request to the EURDEP contact points.
2. **Learns each station's baseline:** the median of its history, kept in `data/station_hist.dets` so a restart doesn't need a new warm-up. It flags any **excess** above the baseline's noise.
3. **Fetches the weather** from Open-Meteo on two grids: Europe at 3° (748 points, hourly, 11 days, every 6 h) and the Northern Hemisphere at 6° (960 points, hourly, 16 days, every 12 h), continued to ~30 days by ECMWF's extended-range forecast (EC46 ensemble mean, 6-hourly, daily; its 10 m wind scaled to the forecast's transport strength on the days both cover). Wind, rain, cloud cover and temperature. A place uses Europe's grid inside it, blended into the hemisphere's over Europe's outer 3°, and the hemisphere's elsewhere; longitude wraps at the date line, so particles can circle the hemisphere. About 7,300 Open-Meteo calls a day (free tier: 10,000); every part is saved in the data volume and reused on restart.
4. **Predicts, for each selected point (an eSE entity):** baseline + rain washout (radon progeny) + plume. The plume is carried by Lagrangian puffs on the forecast wind, released from stations whose excess is official or corroborated. It runs as a 5-member wind ensemble, giving a mean and a min–max band.

5. **Alerts through eSE:** a point whose forecast reaches "low" or above, or that a plume reaches, raises a limit alert and becomes degraded. Its procedure `alert-on-forecast` proposes `publish_alert` when the forecast level rises. eSE's Safety Validator decides it with `radmon_alert_rules`: a minimum level, and no repeat at the same or a lower level within 6 h. Each regional manager aggregates its points and opens an incident when any are degraded.

The model is screening-level and documented in `radmon_dispersion.erl`. It is not a regulatory dispersion model, because no source term or nuclide is known.

## Run

PQCF comes from the team's private Gitea. `scripts/gitea-auth.sh` gives git the token from
`~/.git_mirror_token` (or `GITEA_TOKEN_FILE`) through the environment only:

```sh
scripts/gitea-auth.sh rebar3 compile
RADMON_ADMIN_TOKEN=secret scripts/gitea-auth.sh rebar3 shell          # or: rebar3 release
open http://localhost:8090/
rebar3 eunit
```

## Docker (nginx + backend)

```sh
cp .env.example .env        # set RADMON_ADMIN_TOKEN and GITEA_TOKEN_FILE
docker compose up -d --build
open http://<host>:8110/    # the map; /embed.html, /embed.js, /api/... behind the same nginx
```

- `web` (nginx) serves the map and the embed loader as static files and proxies `/api/` to `backend`. It is the only published port (`RADMON_HTTP_PORT`, default 8110).
- The backend build reads the Gitea token as a BuildKit secret (`gitea_token`, from `GITEA_TOKEN_FILE`), only for fetching dependencies: it is in no layer of the image.
- `backend` is the Erlang release. It isn't published, and its data (station history, points) lives in the `radmon-data` volume.
- The stack uses an explicit subnet (`RADMON_SUBNET`, default 10.231.20.0/24), because this host's default Docker address pools are exhausted.
- Leaflet 1.9.4 is self-hosted in `priv/www/vendor/leaflet` (verified against the npm registry's SHA-512; see `SOURCE.md`), so the page loads no script from another host. That matters when a site mounts the service on its own origin.
- The basemap is OpenStreetMap's standard tiles, which are fine for a preview. For production, pass your own tile server with `?tiles=https://…/{z}/{x}/{y}.png`.

## Release simulations

"Simulate release" on the map: one or up to 50 sources (click to add, click a source to remove; nuclide, activity per source, duration, height; through the API each source can have its own nuclide, activity, height and a start delay) followed for up to 30 days. Runs on eSE on a node of its own (`radmon_sim_node`, an OTP peer over standard I/O): one entity (`radmon_src_entity`) per source and wind variant owns its particles; eSE's clock steps them all 3 hours at a time in parallel partitions, with a barrier per step, and a cluster manager adds up the totals. Each source's dose uses its own nuclide's coefficients. A single source falls back to PQCF tasks if the node can't start. 20,000 particles on 5 wind variants (`pq_sde` steps on the forecast wind), with decay, dry deposition and rain washout. A particle crossing the grid's edge leaves, and its activity is counted. Terrain (NOAA ETOPO1: 0.1° over the region, 0.25° over the hemisphere, fetched once into the data volume): heights are counted above the ground; in stable air (classes E, F) a particle near the ground can climb only about U/N, so a ridge higher than that turns it along the slope or holds it; particles aloft keep their altitude above sea level, so mountains reach up to them. Can be switched off per run for comparison. Every 3 hours the map shows the particles (near the ground or aloft), the added dose rate or the deposition, with the wind animation at the same moment. A player bar at the bottom plays the first 3, 10 or 30 days (or the whole run) in 5, 10, 20 or 40 seconds; the particles of every frame are loaded at once and drawn on their own canvas. Closing the panel keeps the simulation on the map. Finished runs are saved in the data volume (the last 10) and survive restarts. Frames after day 11 run on EC46 and are marked as far less certain. A 10-day run takes about 1 minute, a 30-day run about 5.

## Integration

- [Averato Messenger](docs/integration/averato-messenger.md): iframe on an HTTPS host, `frame-src`, alerts, endpoints.
- [TechUpgrade tenant](docs/integration/techupgrade.md): mounted under `/radiation/` on the TechUpgrade origin, React components, alerts.

## API

| | |
|---|---|
| `GET /api/health`, `/api/sources` | status |
| `GET /api/stations` | readings, baseline, excess, level |
| `GET /api/wind?t=UNIX` | wind grid at the nearest forecast hour |
| `GET /api/plume` | current plume sources and model run |
| `GET /api/points`, `POST /api/points` `{"name","lat","lng"}`, `DELETE /api/points/:id` | the selected points (writes need `Authorization: Bearer $RADMON_ADMIN_TOKEN`) |
| `GET /api/forecasts`, `/api/forecasts/:id` | hourly `mean/min/max/base/rain/plume`, `peak`, `affected_by` |
| `GET /api/alerts` | alerts published through eSE's Safety Validator (latest 200) |
| `GET /api/regions` | each regional eSE cluster manager's latest aggregate and incident |

## Embedding (TechUpgrade tenant, Averato messenger, any page)

```html
<div data-radmon data-lat="43" data-lng="24" data-zoom="6" data-layers="stations,wind,points"
     data-point="<point id>" style="height:480px"></div>
<script src="https://<host>/embed.js" async></script>
```

Or use an iframe of `/embed.html?lat=…&lng=…&zoom=…&layers=…&point=…&theme=dark`.
The `frame_ancestors` setting in `config/sys.config` limits which sites may embed it.

## Layout

```
radmon_sup (rest_for_one)
  radmon_stations       sources → baselines, excess, plume sources
  radmon_wind           Open-Meteo forecast field (persistent_term)
  radmon_plume          a PQCF task per (ensemble member, source) → puff tracks (ETS)
  ese_sup               eSE: owners in 8 partitions, steppers, Safety Validator shards, managers
  radmon_swarm          eSE realtime clock + 11 regional cluster managers; alert log
  radmon_points         selected points (dets) → ese:start_entity, one radmon_point_entity each
radmon_dispersion       stability, σ growth, depletion; trajectories by pq_integrators:dopri5
radmon_plume_task       the pq_task behaviour
radmon_forecast         a point's forecast (pure)
radmon_point_entity     the ese_entity domain
radmon_alert_rules      the ese_rules domain
radmon_web / radmon_h_api / radmon_h_headers   cowboy
```

## Still to do

- **Spreading work over the DGX nodes:** set `plume_exec` to `{nodes, [...]}`, with `{pq, [{task_modules, [radmon_plume_task]}]}` on each node. The wind field then travels with every task; moving it to `pq_rstore` by key is the next step for that.
- **eagent owners:** eSE's `agent` setting, which gives each regional manager or point an eagent that analyses its incidents. Right now incidents use eSE's no-model path, `incident_rules/1`.
- **Durable eSE store:** set `store_dir` so owners' state, including the last alert per point, survives restarts.
- **More sources:** add other national networks with licences that allow reuse, plus a Safecast real-time endpoint.
- **Notifications:** push `radmon_alerts:publish/3` to Averato messenger.
- **Scenarios:** a what-if source injection for demos and exercises.
