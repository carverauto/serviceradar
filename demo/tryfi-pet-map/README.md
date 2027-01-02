# TryFi Pet Map & Geofences Dashboard

Interactive Mapbox and deck.gl dashboard built with `@carverauto/serviceradar-dashboard-sdk` for monitoring TryFi GPS dog collars, allowed geofence zones, recent walk trails, charging bases, and breach alerts.

## Data Frames

See [dashboard.config.mjs](dashboard.config.mjs) for the SRQL queries, required
frames, row limits and settings schema.

## Settings

The map draws zones from its own `allowed_zones` setting. Enter a JSON string
containing the zone array as shown in [sample-settings.json](sample-settings.json).
To change which boundaries trigger alerts, edit the
[plugin schedule](../../go/cmd/wasm-plugins/tryfi/README.md#configuration).

The map initially centers on a collar, then a charging base if no collar is
visible. It uses `default_center_lat` and `default_center_lon` when neither is
available. `default_zoom` applies in all three cases. The map's
`low_battery_warn_pct` controls highlighting independently of alert thresholds.

## Local Preview and Build

```bash
sfw npm install
sfw npm run validate
sfw npm run build
```

The built artifacts (`dist/manifest.json` and `dist/renderer.js`) are bundled into the `tryfi-pet-tracking` Solution Pack under `elixir/serviceradar_core/priv/solution_packs/tryfi-pet-tracking/dashboard_packages/tryfi-map/`. Do not commit `node_modules/` or `dist/`.
