## 1. Domain Service, Ash Resource & API
- [ ] 1.1 Add CNPG migration updating `platform.sync_device_location()` (`device_location_sync` trigger) from `lat != 0 AND lon != 0` to `NOT (lat = 0 AND lon = 0)` plus a one-time backfill reconciling pre-existing `platform.ocsf_devices` rows with valid `(0, lon)` or `(lat, 0)` metadata and `location IS NULL`, and add `ServiceRadar.Inventory.DeviceLocation` domain service handling matching coordinate validation (`lat` in `[-90, 90]`, `lon` in `[-180, 180]`, reject only `(0, 0)`), `location_source`, `location_pinned`, `site_code`, `site_name`, and audit events.
- [ ] 1.2 Expose `location`, `latitude`, `longitude`, `location_source`, `location_pinned`, `site_code`, and `site_name` projections/actions on `ServiceRadar.Inventory.Device`.
- [ ] 1.3 Add RBAC-protected HTTP/JSON endpoints (`GET /api/v1/devices/:uid/location`, `PATCH /api/v1/devices/:uid/location`, `DELETE /api/v1/devices/:uid/location`) returning canonical `location` point plus coordinate/site metadata and register narrow-scope route coverage in `NarrowScopes`.
- [ ] 1.4 Update `DeviceDiscoveryIngestor` to respect `location_pinned: true` (never overwriting operator-pinned coordinates) while applying incoming IPAM coordinates when unpinned.

## 2. SRQL Spatial Projection & Filtering
- [ ] 2.1 Project `location`, `latitude`, `longitude`, `site_code`, `site_name`, `location_source`, `location_pinned`, and `has_location` in `rust/srql/src/query/devices.rs`.
- [ ] 2.2 Add PostGIS `near:lat,lng,radius` (using `ST_DWithin(location, ST_SetSRID(ST_MakePoint(lng, lat), 4326)::geography, radius_m)`), `location_pinned:true|false`, and `has_location:true|false` filters to `in:devices`, with regression tests covering both newly written and upgrade-backfilled equator `(0, 30)` and prime-meridian `(51, 0)` devices.
- [ ] 2.3 Register the new fields (`location`, `latitude`, `longitude`, `site_code`, `site_name`, `location_source`, `location_pinned`, `has_location`) and spatial filter hints in `elixir/web-ng/lib/serviceradar_web_ng_web/srql/catalog.ex` and add Rust + Elixir regression tests.

## 3. Device Details Mapbox Location Picker UI
- [ ] 3.1 Extend `MapboxLocationPicker.js` hook to support bidirectional synchronization with latitude/longitude text inputs, pin drag/click updates, coordinate clearing, and token-free fallback basemap rendering.
- [ ] 3.2 Add the Device Location panel/modal to `device_live` showing current map placement, synced latitude/longitude inputs, site label, source badge (`manual` vs IPAM), and pin-override toggle backed by `DeviceLocation`.
- [ ] 3.3 Add LiveView and API tests covering pin placement, manual coordinate entry, invalid coordinate rejection, and clearing.

## 4. IPAM Site Coordinate Ingestion
- [ ] 4.1 Update NetBox Wasm plugin (`go/cmd/wasm-plugins/netbox/main.go`) to fetch site `latitude`/`longitude` from `/api/dcim/sites/` (cached per run), populate `sdk.DeviceLocation`, and add unit tests with synthetic RFC 5737 fixtures.
- [ ] 4.2 Update Armis syncsource (`go/pkg/agent/syncsources/armis/`) to extract site latitude/longitude when present in site metadata, emit `DeviceLocation`, and add unit tests with synthetic RFC 5737 fixtures.

## 5. Backbone NetMap Replay & Dashboard SDK Package
- [ ] 5.1 Add bounded periodic topology + directional link utilization/error snapshot storage and `GET /api/v1/topology/replay` time-range endpoint.
- [ ] 5.2 Build and publish the `backbone-netmap` dashboard package using `@carverauto/serviceradar-dashboard-sdk` consuming supported SRQL frames (`in:devices`, `in:interfaces`, `in:timeseries_metrics` / `in:snmp_metrics` / `in:gnmi_metrics`) and live/replay topology utilization APIs, with Mapbox/deck.gl rendering, site/node CPU+memory+uptime cards, speed-scaled utilization links, error/discard outline alerts, map lenses, and historical replay scrubber.
- [ ] 5.3 Add end-to-end verification tests for replay API and NetMap package manifest/frame contracts against supported SRQL entities and topology APIs.
