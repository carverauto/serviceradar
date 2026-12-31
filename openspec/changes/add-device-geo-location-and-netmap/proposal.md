# Change: Add Device Geo-Location Editing, IPAM Coordinate Ingestion, and Backbone NetMap

## Why
Network operators replacing Observium need geographic topology visibility ("NetMap") showing routers and switches placed at their real physical coordinates with live utilization-colored links, node CPU/memory cards, and historical replay. ServiceRadar already ships PostGIS 3.6.2, a `platform.ocsf_devices.location` geography column synced by trigger from `metadata->>'latitude'`/`'longitude'`, `MapboxLocationPicker.js`, and `@carverauto/serviceradar-dashboard-sdk`, yet device coordinates are not exposed in Ash, SRQL, the HTTP API, or the Device Details UI, and IPAM integrations (NetBox, Armis) do not populate site coordinates.

## What Changes
- Expose canonical device geographic coordinates (`latitude`, `longitude`, `location`, `site_code`, `site_name`, `location_source`, `location_pinned`) on `ServiceRadar.Inventory.Device`, SRQL `in:devices` (including `near:lat,lng,radius` PostGIS spatial filtering), and authenticated RBAC HTTP/JSON APIs (`GET`/`PATCH`/`DELETE /api/v1/devices/:uid/location`), and update the `device_location_sync` trigger with a one-time backfill so both existing and future valid equator and prime-meridian coordinates are populated while rejecting `(0, 0)`.
- Add an interactive Mapbox location picker (with token-free fallback basemap) plus synchronized manual latitude/longitude inputs and clear/reset controls to the Device Details UI, backed by the same domain service and HTTP API.
- Extend IPAM and inventory sync integrations (NetBox Wasm plugin and Armis syncsource) to populate `sdk.DeviceLocation` (`latitude`, `longitude`, `site_code`, `site_name`) from upstream site metadata while respecting operator-pinned coordinate precedence.
- Add historical topology snapshot indexing and replay endpoints so Backbone NetMap can scrub topology and directional link utilization over time.
- Ship an Observium-parity Backbone NetMap reference dashboard package built with `@carverauto/serviceradar-dashboard-sdk` featuring geographic node cards (CPU/memory/uptime/availability), speed-scaled links colored by utilization with error/discard outline alerts, map lenses, and historical replay.

## Impact
- Affected specs: `device-inventory`, `srql`, `sync-service-integrations`, `topology-god-view`, `dashboard-sdk`
- Affected code:
  - `elixir/serviceradar_core/lib/serviceradar/inventory/device.ex` and location domain service
  - `elixir/serviceradar_core/priv/repo/migrations/` (update `platform.sync_device_location()` trigger to reject only `(0, 0)` and backfill existing valid equator/prime-meridian rows with `location IS NULL`)
  - `elixir/serviceradar_core/lib/serviceradar/inventory/device_discovery_ingestor.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/` (device location API + `NarrowScopes`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/device_live/` + `assets/js/hooks/MapboxLocationPicker.js`
  - `rust/srql/src/query/devices.rs` and `elixir/web-ng/lib/serviceradar_web_ng_web/srql/catalog.ex`
  - `go/cmd/wasm-plugins/netbox/main.go`, `go/pkg/agent/syncsources/armis/`
  - `elixir/serviceradar_core/lib/serviceradar/network_discovery/topology_graph/` (snapshot replay)
  - `~/src/serviceradar-sdk-dashboard` / dashboard package catalog (`backbone-netmap` package)
