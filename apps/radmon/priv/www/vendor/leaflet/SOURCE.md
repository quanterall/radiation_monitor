Leaflet 1.9.4, BSD 2-Clause (LICENSE).

From the npm registry tarball https://registry.npmjs.org/leaflet/-/leaflet-1.9.4.tgz,
verified on 2026-12-24 against the registry's integrity
sha512-nxS1ynzJOmOlHp+iL3FyWqK89GtNL8U8rvlMOsQdTTssxZwCXh8N2NB3GDQOL+YR3XnWyZAxwQixURb+FA74PA==

Copied unchanged: dist/leaflet.js, dist/leaflet.css, dist/images/*.png.
Self-hosted so the map loads no script from another host: when a site mounts the service on
its own origin (TechUpgrade under /radiation/), the map's code runs with that site's
privileges.
