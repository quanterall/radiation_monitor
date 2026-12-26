# Embedding the map

The map embeds in any web page or app, and its data is a public JSON API.

## The map in a page

An iframe of `/embed.html` (the map without zoom buttons and legend, sized to its frame):

```html
<iframe src="https://RADIATION_HOST/embed.html?lat=42.7&lng=23.3&zoom=6&theme=dark"
        title="Radiation map" loading="lazy" style="border:0;width:100%;height:480px"
        sandbox="allow-scripts allow-same-origin allow-popups" allow="fullscreen" allowfullscreen></iframe>
```

Or the loader, which makes the iframe for every element with `data-radmon`:

```html
<div data-radmon data-lat="42.7" data-lng="23.3" data-zoom="6" style="height:480px"></div>
<script src="https://RADIATION_HOST/embed.js" async></script>
```

The service also works mounted under a path of another site (for example `location /radiation/` in its nginx): the
map finds its API beside itself.

## URL parameters

| Parameter | Values | Default | Use |
| --- | --- | --- | --- |
| `lat`, `lng`, `zoom` | numbers | 42, 20, 4 | Where the map opens |
| `layers` | `stations`, `wind`, `points`, comma-separated | all three | What is shown |
| `point` | a forecast point id | none | Opens that point's 48-hour forecast panel |
| `sim` | a simulation id | none | Opens a finished release simulation and plays it |
| `theme` | `light`, `dark` | the device setting | Panel colours |
| `basemap` | `sat`, `today`, `map` | `sat` | Satellite, satellite with yesterday's clouds, streets |
| `windspeed` | `slow`, `normal`, `fast` | `normal` | Wind animation speed |
| `windcolor` | `speed`, `temp` | `speed` | Wind coloured by speed or air temperature |
| `tiles` | a tile URL with `{z}/{x}/{y}` | OpenStreetMap | Street basemap for production |
| `api` | a base path or URL | beside the page | Only when the API is elsewhere |

## Alerts

`GET /api/alerts` returns the alerts that still hold, newest first: `id` (the forecast point's), `name`, `lat`, `lng`,
`level` (`low`, `elevated`, `high`, `critical`: above 0.3, 0.5, 1 and 10 µSv/h), `max` (µSv/h), `peak_t` and `at` (Unix
seconds). `level`, `max` and `peak_t` follow the current forecast; `at` is when the alert was published. A point leaves
the list when its 48-hour forecast falls below "low". `GET /api/alerts/history` returns the latest 200 as published.
The same or a lower level isn't published again for a point within 6 hours. Both lists are empty after a restart, and
levels that are still raised are published again.

To show the present state, poll `/api/alerts` every 60 s. To notify, poll `/api/alerts/history` and treat (`id`, `at`)
as an alert's identity. Always state that it is a forecast from public data, not an official warning, and that official
information comes from national authorities.

## Security

- Set `frame_ancestors` (and the `frame-ancestors` header in `docker/nginx.conf`) to the sites allowed to embed
  the map.
- An embedding page with a Content Security Policy needs the map's host in `frame-src`.
- The admin token (`RADMON_ADMIN_TOKEN`) belongs on servers only, never in a browser.
- Keep the map's attribution line visible: several data sources require it.
