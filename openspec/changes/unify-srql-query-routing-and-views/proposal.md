# Change: Unify SRQL Cross-Page Query Routing, Visualization, and Entity Views

## Why

An audit of all 98 SRQL `Entity` variants in `rust/srql/src/parser/entity.rs` against `ServiceRadarWebNGWeb.SRQL.Catalog`, `ServiceRadarWebNGWeb.SRQL.Page`, and every LiveView in `elixir/web-ng` uncovered six systemic gaps that cause SRQL queries to misroute, silently drop filters, dump raw JSON, or omit visualizations depending on which page the operator started from:

1. **Missing entities in the UI catalog (18 of 98)**: `cases`, `recommendations`, `device_graph`, `graph`/`graph_dql`, all 7 `virtualization_*` entities, `otel_metric_points`, `timeseries_metric_interface_hourly`, `timeseries_metric_disk_hourly`, `otel_services`, `endpoint_package_catalog`, `source_fact_disagreements`, and `device_availability_history` are parsed by Rust SRQL and RBAC-gated in `SRQL.EntityAccess`, yet absent from `SRQL.Catalog`. Submitting any of them from `/devices` falls back to `/devices` and renders blank device rows.
2. **Missing routes in the UI catalog (8 entities)**: `horizon_outages`, `horizon_bgp`, `horizon_zombies`, `horizon_paths`, `horizon_isp_accountability`, `plugin_fleet`, `addon_statuses`, and `security_events` exist in `SRQL.Catalog` with no `route:`, so cross-page navigation always stays on the current page.
3. **Missing alias resolution (110 aliases across 51 entities)**: Everyday Rust aliases such as `in:metrics`, `in:traces`, `in:snmp`, `in:timeseries`, `in:cameras`, `in:flow`, `in:alert`, `in:device`, `in:agent`, `in:interface`, `in:packages`, `in:findings`, `in:pdns`, `in:ioc_matches`, `in:slo`, and `in:vms` are not in `@entity_aliases`. Entering `in:metrics` on `/devices` misses `otel_metrics` and runs inside `/devices`.
4. **Query-ignoring or mismatched target routes (14 routes)**: Nine non-device entities (`merge_audit`, `device_revival_audit`, `device_identifiers`, `identity_reconciliation_runs`, `identity_evidence_edges`, `identity_decisions`, `sweep_results`, `sweep_coverage`, `device_sweep_overlap`) route to `/devices` even though `DeviceLive.Index` only renders devices. Five entities (`endpoint_packages`, `endpoint_inventory_status`, `endpoint_vulnerability_assessments`, `slo_evaluations`, `rum`) route to static `/dashboards/:slug` views that ignore `?q=`. Existing domain pages (`/security`, `/security/threat-intel`, `/devices/deduplication`, `/spatial/field-surveys`, `/diagnostics/mtr`, `/settings/networks`, `/settings/networks/composite-checks`, `/settings/agents/addons/fleet`, `/settings/agents/plugins`) do not read `?q=`.
5. **Trapped `srql_submit` handlers and broken `stats:`/`bucket:` routing**: Four LiveViews (`DashboardHubLive`, `DashboardPackageLive.Show`, `DeviceLive.Show`, `InterfaceLive.Show`) override `srql_submit` and trap cross-entity queries on the current route. Submitting `stats:` aggregations or `bucket:` downsamples on row-oriented list views (`/devices`, `/observability/logs`, etc.) renders broken rows instead of charts.
6. **Raw JSON dumps, empty columns, and missing visualizations**: Legacy raw tables (`<.srql_results_table>`) and `Jason.encode!` detail views expose raw JSON blobs and empty/placeholder columns (`agent_id`, `if_index`, `unknown`), and metric entities are fragmented across `/observability/metrics`, `/dashboard`, and unrouted views without consistent automatic charts or clickable detail modals.

## What Changes

- **Complete 98-entity and ~210-alias parity**: Register every Rust SRQL `Entity` and parser alias in `SRQL.Catalog` and enforce Rust-to-Elixir parity via an automated CI test across `rust/srql/src/parser/entity.rs`, `SRQL.EntityAccess`, and `SRQL.Catalog`.
- **Universal cross-page and query-shape-aware routing**: Route every `srql_submit` and `srql_builder_run` across all LiveViews through a unified `SRQLPage` router that resolves entity aliases, respects single-resource context only when the query targets the active resource, and routes `stats:` / `bucket:` queries to visualization-capable explorers when a list view cannot render aggregated frames.
- **Query-aware route invariant**: Guarantee that every `route:` declared in `SRQL.Catalog` genuinely executes and renders the submitted `?q=` query for every entity routed to it. Upgrade existing domain pages that currently ignore `?q=` and re-route misrouted entities away from `/devices` and static `/dashboards/:slug`.
- **Unified SRQL Explorer (`/explore`) and shared presentation engine**: Extract and generalize the zero-raw-JSON presenter, empty-column omission, metric chart auto-selection, and clickable detail modal architecture into shared `SRQL.ResultPresenter`, `SRQL.ResultViewer`, and `SRQL.ResultDetailModal` modules. Retire `<.srql_results_table>` everywhere.
- **Visualizations on every metric, downsample, and stats query**: Unify all 11 metric entities (`otel_metrics`, `otel_metric_points`, `timeseries_metrics`, `timeseries_metric_interface_hourly`, `timeseries_metric_disk_hourly`, `snmp_metrics`, `cpu_metrics`, `memory_metrics`, `disk_metrics`, `process_metrics`, `netperf_metrics`) plus `rum`, `slo_evaluations`, and `capacity_forecasts` with automatic Gauge / Line / Bar / Stat visualizations and clickable Metric Details modals with async series history.
- **New dedicated domain views**: Add purpose-built, `?q=`-aware views for Virtualization (`/inventory/virtualization`), Endpoint Software & Vulnerabilities (`/inventory/software`), Horizon Internet Intelligence (`/observability/horizon`), Identity & Audit (`/devices/identity`), and Observability Service Catalog (`otel_services`), plus structured presenters for `cases`, `recommendations`, and topology graph queries (`device_graph`, `graph`).
- **API-first catalog and `viz` contract**: Extend `GET /api/srql/catalog` and SRQL query responses (`viz` metadata) with canonical `aliases`, `view_family`, `default_visualization`, `supports_stats`, `supports_downsample`, and `query_shape` so Web LiveViews, Mobile, CLI, and MCP share one presentation and routing contract.

## Impact

- Affected specs: `srql`, `build-web-ui`
- Affected code:
  - `rust/srql/src/parser/entity.rs` and `rust/srql/src/query/` (viz metadata / parity verification)
  - `elixir/web-ng/lib/serviceradar_web_ng/srql/entity_access.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/srql/catalog.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/srql/page.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/srql/result_presenter.ex` (new shared module)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/srql/result_viewer.ex` (new shared component)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/srql/result_detail_modal.ex` (new shared modal)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/explore_live/` (new `/explore` universal SRQL explorer)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/virtualization_live/` (new `/inventory/virtualization`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/software_inventory_live/` (new `/inventory/software`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/horizon_live/` (new `/observability/horizon`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/identity_audit_live/` (new `/devices/identity`)
  - Existing LiveViews upgraded for `?q=` fidelity, cross-routing, and zero-raw-JSON presentation (`dashboard_live`, `device_live`, `interface_live`, `log_live`, `security_live`, `diagnostics_live`, `deduplication_live`, `spatial_live`, `settings/*`, `dashboard_hub_live`, `dashboard_package_live`, `authored_dashboard_live`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/router.ex` and `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/srql_catalog_controller.ex`
