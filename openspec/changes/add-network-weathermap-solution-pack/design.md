# Design: Network Weathermap SDK Dashboard and Solution Pack

## Visual & Layout Architecture
The dashboard recreates the NetMap dark geographic weathermap aesthetic while staying 100% self-contained and air-gap safe:
- **Vector Geographic Backdrop:** Embedded simplified Natural Earth 110m country outlines projected with Web Mercator in SVG (`#0c141f` ocean, `#152232` landmass fill, `#3c5570` borders). Bounds auto-fit to the active map's georeferenced sites (or an operator-selected region preset such as Europe, North America, Asia-Pacific, or Global) with smooth wheel zoom and drag pan.
- **Bidirectional Tapered Half-Arrows:** Every link between two sites renders two opposing directional arrow polygons meeting tip-to-tip at the midpoint (with a clean 3px gap at the center):
  - `A -> B` half-arrow represents forward/egress traffic (`tx_bps`); `B -> A` half-arrow represents reverse/ingress traffic (`rx_bps`).
  - Arrow shaft width scales logarithmically/piecewise with throughput or capacity; color reflects utilization against the active map's `warn_pct` (default `50%`, amber `#c89635`) and `crit_pct` (default `80%`, crimson `#d9534f`), with healthy emerald (`#4f9a62`) below warning and dashed muted slate for down links.
  - Each directional half carries a dark bordered rate badge (`#101925` fill, `1px solid rgba(226,232,240,0.55)`, tabular numerals such as `3.5G`, `293M`, `39G`, `490M`).
- **Site Markers:** Dark-core emerald-ringed circular markers (amber/crimson ring when alerts or degraded devices exist at the site) with automatic angular label placement avoiding adjacent link vectors.
- **Floating Bottom Timeline Bar:** Translucent dark bar containing:
  - Native `<button>` `Pause` / `Play` control for timeline replay,
  - Green area sparkline representing aggregate network throughput over the window overlaid with an accessible native `<input type="range">` scrubber displaying a vertical white playhead line and formatted `aria-valuetext`,
  - Tabular `HH:MM` timestamp (or `LIVE`), active map title/caption, and optional Tour countdown indicator.

## SRQL-Driven Multi-Map Configuration & Tour Engine
- **Data Ingestion:** Reads `devices`, `interfaces`, `snmp_metrics`, and `gnmi_metrics` SRQL frames plus `/api/v1/topology/replay` (for live topology links and historical replay buckets). When live frames contain interfaces/metrics without explicit replay edges, the view-model cleanly falls back to deriving site-to-site links from interface neighbor/metadata references or lets operators toggle the synthetic European backbone preview fixture to test layout, scrubbing, and tour transitions immediately.
- **Multi-Map Profiles:** Seeded from Solution Pack install-time `settings` (`default_devices_srql`, `default_interfaces_srql`, `default_metrics_srql`, `tour_enabled`, `tour_interval_seconds`, `utilization_warn_pct`, `utilization_crit_pct`) and customizable per operator inside a native `<dialog>` slide-over drawer persisted through `useDashboardPreferences().set("weathermap_config", ...)`. Each map stores:
  - `id`, `name`, `subtitle`
  - `devices_query`, `interfaces_query`, `metrics_query`
  - `region` (`auto`, `europe`, `north_america`, `asia_pacific`, `global`)
  - `warn_pct`, `crit_pct`
- **Dynamic SRQL Switching & Tour Timer:** Switching the active map (via HUD selector, keyboard/prev/next buttons, or the automatic Tour timer) updates the active map state, invokes `useDashboardSrql().update(primaryQuery, {devices, interfaces, snmp_metrics})` so live frames re-query for that map's SRQL scope, and resets the Tour dwell timer (`tour_interval_seconds`, clamped to `5..300` seconds). Tour automatically pauses while the configuration dialog is open (and optionally while hovering over a link/node).

## Security & Secret-Free Compliance
- The bundled `dashboard_packages/network-weathermap/manifest.json` and all pack JSON files remain strictly secret-free and 7-bit ASCII.
- All fixtures and tests use synthetic RFC 5737 IP space (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`), `example.net` hostnames, and synthetic European city names matching the classic NetMap showcase.
- Bundled renderer installation enforces the PR #8420 two-step approval trust boundary (Stage -> Admin Enable -> Managed Route Bind).
