## ADDED Requirements

### Requirement: Built-In Network Weathermap Solution Pack and SDK Dashboard
The system SHALL ship the built-in `io.serviceradar.network-weathermap` Solution Pack offline under `elixir/serviceradar_core/priv/solution_packs/network-weathermap/` (`pack_format_version: 1`, `slug: "network-weathermap"`, `version: "0.1.0"`).
The pack MUST declare typed `config` parameters for the default SRQL queries (`devices_srql`, `interfaces_srql`, `metrics_srql`), Tour mode defaults (`tour_enabled`, `tour_interval_seconds`), map appearance defaults (`map_theme` supporting `dark`, `light`, or `auto`, and optional `show_basemap`), utilization thresholds (`utilization_warn_pct`, `utilization_crit_pct`), and managed route title (`dashboard_title`), along with one declarative link-health check (`weathermap-link-health`), two stateful alert rule templates (`weathermap_link_down` and `weathermap_link_utilization_high`), one portable authored overview fallback dashboard (`network-weathermap-overview`), and one required bundled `dashboard-browser-module-v1` SDK dashboard package (`io.serviceradar.network-weathermap-dashboard`, `version: "0.1.0"`, `route_slug: "network-weathermap"`, `placement: "map"`).
The SDK dashboard source package MUST live at `demo/network-weathermap-dashboard/` using `@carverauto/serviceradar-dashboard-sdk` with synthetic RFC 5737 sample data, support configuring multiple SRQL-backed weathermaps and cycling through them via an operator-controlled Tour mode with configurable dwell delay (`5` to `300` seconds), and the built bundle copied into `dashboard_packages/network-weathermap/` MUST satisfy `ServiceRadar.Dashboards.Manifest.from_json/1`, `SecretFreeValidator`, exact lowercase SHA-256 verification against both `renderer.sha256` and `manifest.files`, and 7-bit ASCII encoding.

#### Scenario: Built-in Network Weathermap pack is discovered offline and passes validation
- **GIVEN** a ServiceRadar deployment with no internet egress
- **WHEN** `ServiceRadar.Catalog.BuiltinPacks.get_pack/1` loads `"network-weathermap"` or `"io.serviceradar.network-weathermap"`
- **THEN** validation succeeds through `PackManifest.validate_pack_tree/2`, `SecretFreeValidator`, `SvgSanitizer`, and `SchemaValidator`
- **AND** `PackArchive.build/1` round-trips deterministically with identical SHA-256 digests

#### Scenario: Bundled Network Weathermap SDK dashboard enforces admin approval and binds pack config parameters
- **GIVEN** `io.serviceradar.network-weathermap` declares `resources.dashboard_packages` with `required: true`, `route_slug: "network-weathermap"`, and `$pack_param` settings bindings for SRQL queries, Tour mode, and Tour dwell interval
- **WHEN** `ServiceRadar.Catalog.Reconciler.preview/3` runs without an enabled `io.serviceradar.network-weathermap-dashboard` package
- **THEN** dry-run preview succeeds for checks, rules, and the authored fallback dashboard
- **AND** active installation remains blocked until the bundled dashboard package is staged and explicitly enabled by an administrator with `dashboards.packages.enable`

#### Scenario: Operator configures multiple SRQL weathermaps and enables Tour mode with custom delay
- **GIVEN** an operator opens the Network Weathermap SDK dashboard
- **WHEN** the operator configures multiple named weathermaps with distinct SRQL queries, sets the Tour dwell timer delay, and enables Tour mode
- **THEN** the dashboard persists the configuration through `dashboard.preferences.write`, cycles automatically across the configured maps at the configured interval, and dispatches updated SRQL queries via `srql.update` for each active map
