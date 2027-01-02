# TryFi Pet Map & Geofences Dashboard

Interactive Mapbox and deck.gl dashboard built with `@carverauto/serviceradar-dashboard-sdk` for monitoring TryFi GPS dog collars, allowed geofence zones, recent walk trails, charging bases, and breach alerts.

## Data Frames

- `pet_locations` -- `in:timeseries_metrics metric_name:"tryfi.pet.in_allowed_zone" time:last_1h sort:timestamp:desc limit:200`
- `pet_battery` -- `in:timeseries_metrics metric_name:"tryfi.pet.battery_percent" time:last_1h sort:timestamp:desc limit:200`
- `pet_steps` -- `in:timeseries_metrics metric_name:"tryfi.pet.daily_steps" time:last_1h sort:timestamp:desc limit:200`
- `pet_lost_mode` -- `in:timeseries_metrics metric_name:"tryfi.pet.lost_mode" time:last_1h sort:timestamp:desc limit:200`
- `pet_distance_outside` -- `in:timeseries_metrics metric_name:"tryfi.pet.distance_outside_zone_m" time:last_1h sort:timestamp:desc limit:200`
- `pet_error_radius` -- `in:timeseries_metrics metric_name:"tryfi.pet.error_radius_m" time:last_1h sort:timestamp:desc limit:200`
- `base_stations` -- `in:timeseries_metrics metric_name:"tryfi.base.online" time:last_1h sort:timestamp:desc limit:100`

## Settings

- `allowed_zones` -- JSON array of geofence definitions using either polygon rings (`{id, name, polygon: [[lon, lat], ...]}`) or circles (`{id, name, center_lat, center_lon, radius_m}`).
- `default_center_lat`, `default_center_lon`, `default_zoom` -- Initial map viewport when no pet locations exist.
- `low_battery_warn_pct` -- Amber collar highlight threshold (default `20`).

## Local Preview and Build

```bash
npm install
npm run validate
npm run build
```

The built artifacts (`dist/manifest.json` and `dist/renderer.js`) are bundled into the `tryfi-pet-tracking` Solution Pack under `elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/dashboard_packages/tryfi-map/`. Do not commit `node_modules/` or `dist/`.
