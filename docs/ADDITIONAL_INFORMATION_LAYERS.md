# Additional Information Layer Module

> English | [简体中文](ADDITIONAL_INFORMATION_LAYERS.zh-CN.md) · Updated 2026-09-06

Additional information layers are a plug-in boundary separate from base maps, personal data, and offline resource packs. The module owns short-lived provider differences, caching, refresh policy, attribution, and map styling so changing third-party APIs do not spread through the main map application.

## Boundaries

- `services/api/app/live_layers.py`: fixed upstream adapters, common GeoJSON normalization, TTL cache, viewport cropping, graceful degradation, and the open AIS TCP receiver/NMEA decoder.
- `services/api/app/main.py`: `/live/*` routes only validate bounded parameters and invoke the module.
- `web/src/live-layers.js`: catalog, MapLibre sources/layers, visibility, refresh scheduling, popups, and legend entries.
- `web/src/app.js`: creates one module instance, controls the popover, remounts after style reload, and reports map movement.
- `web/information-layers.html`: a standalone console, parallel to map-resource management, for enablement, refresh cadence, connection tests, runtime health, coverage, and license review. Keyed candidates remain a read-only comparison catalog.
- The former contour shortcut now opens this module; contours remain available in the ordinary layer panel.

## Adapter contract

Every adapter returns a GeoJSON `FeatureCollection`. Collection metadata includes `source`, `status`, `fetchedAt`, and `count`. Every feature includes `kind`, `title`, `subtitle`, `observedAt`, `sourceLabel`, `sourceUrl`, `license`, and `detail`. A provider failure returns an empty collection with `status: unavailable` rather than failing the main map.

## Current no-key catalog

| Endpoint | Layer | Cache/refresh baseline |
| --- | --- | --- |
| `/live/earthquakes` | USGS seven-day earthquakes | 60 seconds |
| `/live/wildfires` | NASA EONET wildfire events | 10 minutes |
| `/live/disasters` | GDACS flood/volcano/drought/wildfire notices | 5 minutes |
| `/live/air-quality` | Open-Meteo/CAMS viewport samples | 15 minutes |
| `/live/floods` | Open-Meteo/GloFAS discharge samples | 6 hours |
| `/live/aircraft` | ADSB.lol aircraft | 5–8 seconds |
| `/live/vessels` | Norwegian open AIS and optional China coast AIS | On-demand TCP or 60-second HTTPS snapshots |
| `/live/ocean-buoys` | NOAA NDBC latest observations | 10 minutes |
| `/live/cyclones` | GDACS tropical cyclones | 5 minutes |

`/live/catalog` exposes the machine-readable directory with `keyPolicy: no-key-only`. `/live/status` reports recent in-process checks, while `PUT /live/settings/{layer_id}` persists only `enabled` and `refreshSeconds`. Settings default to `/data/maintenance/live-layer-settings.json` and can be relocated with `LIVE_LAYER_SETTINGS_PATH`.

## Standalone management console

- The map popover remains the quick-toggle surface and links to `/information-layers.html` for management.
- Enablement and refresh cadence are loaded when the map starts. Disabling a source does not remove its adapter or metadata.
- Per-source tests use bounded representative viewports and report object count, latency, and recent failure without changing the map viewport.
- Test-all runs at most three providers concurrently.
- Keyed candidates show authentication and published call limits but are never invoked and no credentials are collected.

## AIS configuration

The default no-registration stream is `153.44.253.27:5631`. The same receiver can point at user-owned AIS hardware with `AIS_TCP_ENABLED`, `AIS_TCP_HOST`, and `AIS_TCP_PORT`. `LIVE_LAYER_SETTINGS_PATH` controls the management-setting file. Positions expire after 15 minutes. Coverage and public-disclosure limits are those of the Norwegian open AIS service.

When that TCP port is unreachable, set `AIS_TRANSPORT=https` in `services/.env` and recreate the API through the normal start command. This selects Kystverket's official [Kystdatahuset realtime GeoJSON API](https://kystdatahuset.kystverket.no/ws/swagger/index.html), without registration or keys. `AIS_TRANSPORT=tcp` retains the original receiver. `AIS_TCP_ENABLED` controls only the TCP receiver; the management-console enable switch controls both transports.

For a personal non-commercial deployment, set `AIS_TRANSPORT=https` and `AIS_CHINA_COAST=true`, then rebuild the API. The overlay offers shortcuts for the Pearl River estuary, Taiwan Strait, Yangtze estuary and Norway. The console tests the Pearl River estuary. The server uses anonymous [Open Waters](https://openwaters.io/api/ais/) snapshots for the China coast and the official Norwegian snapshot elsewhere. It clips coastal queries to 106–127° E and 17–42° N, rounds out to quarter degrees for a shared 60-second cache and asks the user to zoom in above 100 square degrees. Reports expire after 20 minutes and are deduplicated by MMSI. Coverage varies by receiver. A blank area does not establish that no vessels are present.

The map preserves [source credits](https://openwaters.io/ais/faq/license/). Volunteer reports are clickable. AISHub reports contribute to `properties.count` and a transparent map image only. They are excluded from `features` and exports. The adapter omits unconfirmed sources, static messages, gear, buoys and base stations. Do not navigate with this data or redistribute raw positions. Publish only the [aggregate release summary](GITHUB_UPLOAD.md).

API startup does not connect to AIS. A map request or explicit connection test starts the receiver and renews a lease of twice the configured refresh interval, bounded to 30–600 seconds. With no further requests, the receiver disconnects when that lease expires. Disabling the source in the console stops the receiver and blocks new upstream requests. The shared response cache evicts expired entries and keeps at most 128 entries using LRU order.

## Adding an adapter

1. Add a fixed-URL, cached adapter in `live_layers.py` and normalize the common fields.
2. Declare provenance, time, license, coverage, latency, and safety limits.
3. Add a bounded API route and catalog entry.
4. Add one `LIVE_LAYER_DEFINITIONS` entry and its style in `pointLayer()`; keep provider details out of `app.js`.
5. Add unit tests, a stable UI fixture, and source/license documentation.
6. For credentials, read server-side environment variables only and implement 429 backoff. Update the [keyed-source decision catalog](KEYED_DATA_SOURCES.md) and obtain a decision before enabling it.

All layers default off. Air quality and discharge use a 3×3 model sample, ADS-B is limited to a 250-nautical-mile query radius, and disaster/aviation/maritime overlays are situational references rather than safety systems.
