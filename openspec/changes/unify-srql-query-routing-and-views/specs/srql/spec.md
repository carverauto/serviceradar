## ADDED Requirements

### Requirement: Complete Rust-to-Catalog Entity and Alias Parity
The system MUST register every SRQL `Entity` variant and parser alias accepted by `rust/srql/src/parser/entity.rs` in both `ServiceRadarWebNGWeb.SRQL.Catalog` and `ServiceRadarWebNG.SRQL.EntityAccess`, and MUST enforce parity in automated tests.

Each canonical catalog entry MUST declare a non-empty `route`, optional `route_params`, `view_family`, `default_visualization`, and `supported_shapes`, and every parser alias MUST resolve through `SRQL.Catalog.entity/1` to its canonical entry rather than a synthesized fallback.

#### Scenario: Common Rust parser alias resolves to canonical catalog entry
- **WHEN** an operator submits `in:metrics time:last_15m` or `in:vms` or `in:traces` from any page
- **THEN** `SRQL.Catalog.entity/1` resolves the alias to its canonical entry (`otel_metrics`, `virtualization_guests`, `otel_traces`) with its declared route and filter metadata

#### Scenario: Automated parity test catches unmapped Rust entity or alias
- **WHEN** a new `Entity` variant or alias is added to `rust/srql/src/parser/entity.rs` without a matching entry in `SRQL.Catalog` and `SRQL.EntityAccess`
- **THEN** the `SrqlCatalogParityTest` fails CI reporting the exact unmapped entity or alias

### Requirement: Universal Cross-Page SRQL Query Routing
Every LiveView that renders the global SRQL search input MUST route submitted queries through `SRQLPage.route_target_for_query/2` so that submitting any valid SRQL query from any page navigates to the target entity's canonical view.

Single-resource detail pages (such as `/devices/:uid` or `/devices/:uid/interfaces/:if_uid`) MAY stay on the current route only when the submitted query explicitly targets the same entity and active resource identifier; all other entities and unscoped queries MUST navigate to the target route.

#### Scenario: Submitting a metric query from the Devices page navigates to Metrics
- **WHEN** an operator is viewing `/devices` and submits `in:metrics time:last_15m` or `in:timeseries_metrics metric_type:gnmi`
- **THEN** the LiveView navigates to the canonical metrics route with `?q=` preserved and renders the metric results and visualizations instead of staying on `/devices`

#### Scenario: Submitting a cross-entity query from a device detail or dashboard hub page
- **WHEN** an operator is viewing `/devices/sr:example-device-1` or `/dashboards` and submits `in:flows ip:"198.51.100.10" time:last_1h`
- **THEN** the LiveView navigates to `/observability/netflows` with the query preserved instead of trapping the query on the originating route

#### Scenario: Submitting a same-device query on a device detail page stays in place
- **WHEN** an operator is viewing `/devices/sr:example-device-1` and submits `in:devices uid:"sr:example-device-1"`
- **THEN** the LiveView patches the current device detail page without remounting to `/devices`

### Requirement: Query-Shape-Aware Routing for Stats and Downsample Queries
`SRQLPage.route_target_for_query/2` MUST classify submitted queries into `:rows`, `:stats`, or `:downsample` shapes and route queries whose shape is not supported by the entity's list view to the unified SRQL Query Explorer (`/explore`).

#### Scenario: Submitting a stats aggregation query from an entity list page
- **WHEN** an operator submits `in:devices stats:"count() as total by vendor_name"` from `/devices`
- **THEN** the router detects query shape `:stats` and navigates to `/explore?q=...` so the aggregated counts render as a chart and summary table rather than empty device rows

#### Scenario: Submitting a downsampled time-series query on a log or event entity
- **WHEN** an operator submits `in:logs time:last_6h bucket:5m agg:count` from `/observability/logs`
- **THEN** the router detects query shape `:downsample` and routes to a visualization-capable view that renders a time-series chart and bucketed table

### Requirement: Query-Aware Catalog Route Invariant
Every route declared in `SRQL.Catalog` MUST execute and render the submitted `?q=` query for every entity routed to it, and MUST enforce `SRQL.EntityAccess` RBAC authorization before executing the query.

Catalog entries MUST NOT route queries to static dashboards that ignore `?q=` or to single-entity list views that cannot render the routed entity's columns.

#### Scenario: Routed domain entity honors submitted query filters
- **WHEN** an operator navigates to any catalog target route with `?q=in:<entity> <filter>` (such as `/inventory/software?q=in:endpoint_packages name:openssl` or `/observability/horizon?q=in:horizon_outages time:last_24h`)
- **THEN** the mounted LiveView executes the `?q=` query through the SRQL execution pipeline and renders matching results rather than ignoring `?q=`

#### Scenario: Unauthorized entity query fails closed with RBAC feedback
- **WHEN** an operator without the required permission submits a query for a restricted entity from another page
- **THEN** `SRQL.EntityAccess` denies execution and the target view displays a clear authorization message without leaking data

### Requirement: Extended SRQL Catalog and Viz API Metadata
`GET /api/srql/catalog` MUST include `aliases`, `route`, `route_params`, `view_family`, `default_visualization`, and `supported_shapes` for all registered entities, and SRQL query responses MUST expose `query_shape` and `recommended_chart` in `viz` metadata.

#### Scenario: Catalog JSON endpoint exposes routing and visualization metadata
- **WHEN** a web, mobile, CLI, or MCP client requests `GET /api/srql/catalog`
- **THEN** each entity entry in the JSON payload includes its canonical `aliases`, non-null `route`, `view_family`, `default_visualization`, and `supported_shapes`, and the response ETag changes when those fields change
