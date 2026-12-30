## Context

ServiceRadar exposes a single global SRQL search bar across the web UI. Operators expect that typing any valid SRQL query anywhere in the application -- for example, typing `in:metrics`, `in:timeseries_metrics metric_type:gnmi`, `in:vms`, `in:flows ip:"198.51.100.10"`, or `in:devices stats:"count() as total by vendor_name"` while standing on `/devices` -- routes directly to an appropriate view and presents clean, visual, structured results with zero raw JSON and no empty placeholder columns.

Today, three layers have drifted apart:

- `rust/srql/src/parser/entity.rs` parses **98 `Entity` variants** and **~210 entity aliases**.
- `ServiceRadarWebNG.SRQL.EntityAccess` RBAC-gates all **98 entities and ~210 aliases**.
- `ServiceRadarWebNGWeb.SRQL.Catalog` defines only **81 entries** and **36 aliases**, leaves **8 entries without a `route:`**, misses **18 Rust entities completely**, and points **14 routes** to LiveViews that ignore `?q=` or only render a different hardcoded entity (for example, 9 audit/identity/sweep entities routed to `/devices`, and 5 software/RUM/SLO entities routed to static `/dashboards/:slug` authored dashboards).

In parallel, PR #8243 proved a clean pure-Elixir presentation pattern on `/dashboard?q=...` (`QueryResultPresenter` + `QueryResultModal`): automatic empty/`"unknown"` column omission, recursive JSON decoding into humanized key/value panels and chips, automatic Gauge / Bar / Line chart selection via `<.dashboard_panel_chart>`, and async SRQL series history fetch inside a clickable detail modal. This design generalizes that pattern into the canonical platform-wide SRQL presentation and routing architecture.

## Goals / Non-Goals

- Goals:
  - 100% coverage of all 98 Rust SRQL `Entity` variants and all parser aliases in `SRQL.Catalog`, enforced by an automated cross-layer parity test.
  - Entering any valid SRQL query from any page routes deterministically to a `?q=`-aware view that renders that entity and query shape (`:rows`, `:stats`, or `:downsample`).
  - Zero raw JSON (`{...}`, `[...]`, `Jason.encode!` dumps) in any SRQL result table cell or primary record/metric detail modal.
  - Automatic omission of all-empty or placeholder-only columns (`nil`, `""`, `{}`, `[]`, `"unknown"` on optional identifiers) while preserving genuine numeric `0` and boolean `false`.
  - Automatic visualizations on every metric entity (all 11 metric entities plus RUM, SLO, and capacity forecasts), every `bucket:` downsample query, and every `stats:` aggregation query.
  - Clickable rows opening structured Record or Metric Detail modals with interactive charts and clickable cross-entity links across all SRQL views.
  - API-first catalog and `viz` metadata shared across Web LiveView, Mobile, CLI, and MCP.
- Non-Goals:
  - Replacing existing bespoke operational workflows (such as the Topology God-View canvas, NetFlow visualizer maps, or Authored Dashboard builder); those stay intact and gain clean cross-routing out when the operator submits a different SRQL query.
  - Inventing new SRQL query syntax or changing underlying CNPG / StarRocks storage schemas.
  - Removing opt-in raw payload inspection for debugging logs/events; raw JSON may still be inspected only inside an explicit, collapsed-by-default disclosure in detail views, never in table rows or primary detail panels.

## Decisions

### Decision 1: Single Authoritative Entity & Alias Parity Contract

Every `Entity` variant and string alias in `rust/srql/src/parser/entity.rs` MUST map to a canonical entry in `ServiceRadarWebNGWeb.SRQL.Catalog` with a non-empty `route:` and a valid RBAC mapping in `ServiceRadarWebNG.SRQL.EntityAccess`.

- Add an ExUnit parity test (`SrqlCatalogParityTest`) that reads `rust/srql/src/parser/entity.rs` directly from the workspace (or via a Rust NIF export `SRQL.Native.entity_aliases/0`) and fails CI if:
  1. Any Rust parser entity alias fails to resolve via `Catalog.entity/1` to a declared catalog entry (not the synthetic fallback).
  2. Any declared catalog entry has `route: nil` or `route: ""`.
  3. Any declared catalog route is not a registered LiveView route in `ServiceRadarWebNGWeb.Router` marked `?q=`-aware in the route contract registry.
  4. Any catalog entry or alias is missing from `SRQL.EntityAccess`.
- **Preferred mechanism**: Export `entity_registry/0` from `rust/srql` NIF (`ServiceRadarWebNG.SRQL.Native`) so both runtime catalog validation and tests read the compiled Rust parser truth without fragile regex parsing of `.rs` source files.

### Decision 2: Universal Cross-Page & Query-Shape-Aware Routing

All LiveViews hosting the global SRQL bar MUST delegate `srql_submit` and `srql_builder_run` to `SRQLPage.handle_event/4` (removing trapping overrides in `DashboardHubLive`, `DashboardPackageLive.Show`, `DeviceLive.Show`, and `InterfaceLive.Show`).

- **Single-resource preservation rule**: Detail pages (`/devices/:uid`, `/devices/:uid/interfaces/:if_uid`, `/observability/logs/:id`, `/observability/events/:id`, `/observability/alerts/:id`, `/observability/traces/:id`) pass `scoped_route_matcher:` (or explicit same-resource check) so re-submitting a query scoped to the currently viewed resource (e.g., `in:devices uid:"<current>"`) patches in place, while any other entity or unscoped query navigates to the resolved target route.
- **Query-shape detection (`query_shape/1`)**: Before computing the target route, `SRQLPage.route_target_for_query/2` classifies the query into:
  - `:stats` -- contains `stats:` aggregation clause
  - `:downsample` -- contains `bucket:` or `agg:` downsample clause
  - `:rows` -- standard record query
- **Routing precedence**:
  1. Resolve `in:<entity>` through `Catalog.entity/1` (which resolves all `@entity_aliases`).
  2. Check whether the entity's canonical route declares support for the detected `query_shape` (`supported_shapes: [:rows] | [:rows, :downsample] | [:rows, :stats, :downsample]`).
  3. If supported, navigate to `{route, route_params}` with `?q=<query>`.
  4. If NOT supported (for example, `in:devices stats:"count() as total by vendor_name"` or `in:logs bucket:5m agg:count`), route to `/explore?q=<query>` (the Unified SRQL Query Explorer), which renders automatic stats/downsample charts and a compact table while preserving a one-click "Back to <Entity>" breadcrumb.
  5. `/dashboard?q=<query>` delegates directly to the same shared `ResultViewer` (or redirects to `/explore?q=<query>` while preserving `/dashboard` with no `q` as the Operations Dashboard homepage), keeping all existing shared links working.

### Decision 3: Shared SRQL Presentation Engine (Retire `<.srql_results_table>`)

Generalize the pure presenter + modal architecture from PR #8243 into three reusable modules under `ServiceRadarWebNGWeb.SRQL`:

- `SRQL.ResultPresenter` (pure Elixir, zero LiveView coupling):
  - **Empty/placeholder column pruning**: Drops columns where every row is `nil`, `""`, `{}`, `[]`, or placeholder `"unknown"` for optional identifier/metadata keys (`agent_id`, `gateway_id`, `if_index`, `partition`, `source`, `poller_id`). Always retains numeric `0`/`0.0` and boolean `false`.
  - **Recursive structured decoding**: Parses JSON-encoded strings and nested Elixir maps/lists into typed display tokens (`:kv_pairs`, `:chips`, `:badge`, `:device_link`, `:trace_link`, `:ip_link`, `:timestamp`, `:formatted_number`, `:duration`, `:bytes`, `:rate`, `:percent`). No raw `{...}` or `[...]` JSON string ever passes through unformatted.
  - **Entity-family compact presets**: Defines clean 5-to-7 column responsive tables (fitting `>= 1280px` without horizontal scroll) per `view_family`:
    - `:metric` (`Timestamp`, `Metric`, `Value`, `Target / Device`, `Context`)
    - `:virtualization` (`Name`, `Kind / Status`, `CPU / Memory`, `Storage / Host`, `Cluster`, `Updated`)
    - `:software_vuln` (`Package / CVE`, `Severity / KEV`, `Installed -> Fixed`, `Device`, `Freshness / Status`)
    - `:horizon` (`Timestamp`, `Event / Prefix / ASN`, `Impact / Scope`, `Provider / Peer`, `Status`)
    - `:audit_identity` (`Timestamp`, `Action / Decision`, `Subject / Device`, `Reason / Confidence`, `Actor / Source`)
    - `:security` (`Timestamp`, `Severity`, `Finding / Activity`, `Target / Indicator`, `Source`, `Status`)
    - `:sweep` (`Timestamp`, `Target / Group`, `Status / Coverage`, `Latency / Ports`, `Agent / Profile`)
    - `:graph` (`Node / Edge`, `Type`, `Source -> Target`, `Properties`)
    - `:stats` (auto-sized grouped metric columns with visual bar indicator)
    - `:generic` (ordered non-empty `viz` columns capped to fit viewport, overflow folded into detail modal)
  - **Chart recommendation (`suggest_visual/3`)**:
    - `:stats` with 1 row & numeric columns -> KPI Stat Cards (`:stat_cards`)
    - `:stats` with `>= 2` grouped rows -> Horizontal/Vertical Bar Chart (`:bar`)
    - `:downsample` -> Multi-series Line/Area Chart (`:line`)
    - `:metric` rows -> Top-level summary chart (Gauge for single bounded percent/ratio/utilization, Bar for discrete multi-metric snapshot, Line for multi-sample time series) + per-row modal auto-selection (`:gauge` / `:bar` / `:line`) with user mode override (`Auto / Line / Bar / Gauge`).
- `SRQL.ResultViewer` (Phoenix Component):
  - Renders optional top visualization panel (`<.dashboard_panel_chart>` / KPI strip), responsive compact table (`tabindex="0" role="region"`), pagination controls, empty-state guidance, and error banners.
  - Replaces every call site of `<.srql_results_table>` (`dashboard_live`, `device_live/metric_section_components.ex`, and any future surface).
- `SRQL.ResultDetailModal` (Phoenix Component):
  - Native `<.ui_modal size="xl">` opened by clicking any row.
  - For metric rows: renders interactive `<.dashboard_panel_chart>` with `Auto / Line / Bar / Gauge` toggle, KPI strip (`Latest`, `Min`, `Avg`, `Max`, `Samples`), async full-series SRQL fetch preserving the parent `time:` window, and humanized detail/metadata/tags sections.
  - For non-metric rows: renders humanized structured sections (Identity, Status, Network/Context, Properties, Related Links), `<.user_time>` timestamps, and zero raw JSON in primary panels. Optional collapsed "Raw fields (debug)" disclosure is permitted only on diagnostic entities (`logs`, `events`, `security_events`).

### Decision 4: Complete 98-Entity Routing & View Matrix

Every single one of the 98 Rust `Entity` variants is assigned below to one of four explicit tiers. No entity is left unmapped, and no route is allowed to ignore `?q=`.

#### Tier 1: Existing Dedicated `?q=`-Aware Views (23 entities -- Keep, Fix Aliases, Enforce Zero Raw JSON)

| Entity (`rust/srql`) | Canonical Catalog ID | Target Route | Required Polish |
|---|---|---|---|
| `Devices` | `devices` | `/devices` | Add aliases `device`, `device_inventory`; remove 9 misrouted non-device entities from `/devices`; route `stats:`/`bucket:` to `/explore` |
| `Interfaces` | `interfaces` | `/interfaces` | Add aliases `interface`, `discovered_interfaces`; retire `<.srql_results_table>` on `device_live/metric_section_components.ex` |
| `Agents` | `agents` | `/agents` | Add aliases `agent`, `ocsf_agents` |
| `Gateways` | `gateways` | `/gateways` | Add alias `gateway` |
| `Logs` | `logs` | `/observability/logs` | Structure JSON attributes/metadata cleanly in `log_live/show.ex` (collapse raw JSON disclosure) |
| `Events` | `events` | `/observability/events` | Add alias `activity`; structure event payload in `event_live/show.ex` without raw JSON dump |
| `Alerts` | `alerts` | `/observability/alerts` | Add alias `alert` |
| `Traces` | `otel_traces` | `/observability/traces` | Add aliases `traces`, `trace_spans` |
| `TraceSummaries` | `otel_trace_summaries` | `/observability/traces` | Add aliases `trace_summaries`, `traces_summaries` |
| `Flows` | `flows` | `/observability/netflows` | Add aliases `flow`, `network_activity` |
| `AttributedFlows` | `attributed_flows` | `/observability/flows/attributed` | Add aliases `attributed_flow`, `flow_attributions`, `flow_attribution` |
| `BmpEvents` | `bmp_events` | `/observability/bmp` | Add aliases `bmp_event`, `bmp_routing_events` |
| `BmpPeerSessions` | `bmp_peer_sessions` | `/observability/bmp` | Ensure peer session rows render in dedicated tab when `?q=in:bmp_peer_sessions` |
| `CameraSources` | `camera_sources` | `/cameras` | Add aliases `camera_source`, `cameras`, `camera` |
| `Websites` | `websites` | `/websites` | Verify full `?q=` filtering & cross-routing |
| `PublicEndpoints` | `public_endpoints` | `/inventory/public-endpoints` | Add aliases `public_endpoint`, `k8s_public_endpoints`, `k8s_endpoints`, `vip_inventory` |
| `Services` | `services` | `/services` | Add alias `service` |
| `ServiceAvailability` | `service_availability` | `/services` | Add aliases `service_availability_latest`, `availability_services`; ensure `ServiceLive.Index` renders availability columns cleanly |
| `MonitoredServices` | `monitored_services` | `/services` | Add aliases `monitored_service`, `service_inventory` |
| `DeclarativeCheckResults` | `declarative_check_results` | `/services/checks` | Ensure clickable detail modal has zero raw JSON trace dumps in table |
| `Dashboards` | `dashboards` | `/dashboards` | Add aliases `dashboard`, `authored_dashboards`, `authored_dashboard`; fix `DashboardHubLive` `srql_submit` so non-dashboard queries cross-route! |
| `AnomalyEpisodes` | `anomaly_episodes` | `/observability/anomalies` | Ensure full `?q=` sync + clickable detail modal with zero raw JSON |
| `AnomalyTransitions` | `anomaly_transitions` | `/observability/anomalies` | Ensure transition tab honors `?q=in:anomaly_transitions` |

#### Tier 2: Unified Metric & Performance Explorer (14 entities -- Always Visualized + Clickable Metric Details Modal)

All 11 metric entities plus `capacity_forecasts`, `slo_evaluations`, and `rum` MUST render with automatic visualizations (Gauge / Line / Bar / Stat cards), zero empty columns, zero raw JSON, and clickable Metric Details modals:

| Entity (`rust/srql`) | Canonical Catalog ID | Target Route | Visualizations |
|---|---|---|---|
| `OtelMetrics` | `otel_metrics` (alias: `metrics`) | `/observability/metrics` (`mview=points`) | Auto summary chart + compact table + Metric Details modal |
| `OtelMetricPoints` | `otel_metric_points` (alias: `metric_points`) | `/observability/metrics` (`mview=points`) | Auto summary chart + compact table + Metric Details modal |
| `TimeseriesMetrics` | `timeseries_metrics` (alias: `timeseries`) | `/observability/metrics` (`mview=explorer`) | Auto Gauge/Bar/Line chart + compact table + Metric Details modal |
| `TimeseriesMetricInterfaceHourly` | `timeseries_metric_interface_hourly` (+3 aliases) | `/observability/metrics` (`mview=explorer`) | Throughput/error hourly Line/Bar chart + Metric Details modal |
| `TimeseriesMetricDiskHourly` | `timeseries_metric_disk_hourly` (+1 alias) | `/observability/metrics` (`mview=explorer`) | Disk usage Gauge/Line chart + Metric Details modal |
| `SnmpMetrics` | `snmp_metrics` (alias: `snmp`) | `/observability/metrics` (`mview=explorer`) | Rate/counter Line/Bar chart + Metric Details modal |
| `CpuMetrics` | `cpu_metrics` (alias: `cpu`) | `/observability/metrics` (`mview=explorer`) | Utilization Gauge + Line trend + Metric Details modal |
| `MemoryMetrics` | `memory_metrics` (alias: `memory`) | `/observability/metrics` (`mview=explorer`) | Utilization Gauge + Line trend + Metric Details modal |
| `DiskMetrics` | `disk_metrics` (alias: `disk`) | `/observability/metrics` (`mview=explorer`) | Capacity Gauge + Bar per mount + Metric Details modal |
| `ProcessMetrics` | `process_metrics` (alias: `processes`) | `/observability/metrics` (`mview=explorer`) | Top-process CPU/RAM Bar chart + Metric Details modal |
| `NetperfMetrics` | `netperf_metrics` (alias: `netperf`) | `/observability/metrics` (`mview=explorer`) | Bandwidth/jitter/RTT Line/Bar chart + Metric Details modal |
| `CapacityForecasts` | `capacity_forecasts` (+3 aliases) | `/observability/health` | Forecast horizon Line/Gauge chart + `?q=` execution |
| `SloEvaluations` | `slo_evaluations` (+3 aliases) | `/observability/health` (`tab=slos`) | Budget remaining Gauge + burn-rate Bar chart (replaces query-ignoring `/dashboards/service-availability-noc`) |
| `RumBeacons` | `rum` (+2 aliases) | `/observability/metrics` (`mview=rum`) or `/explore` | Core Web Vitals (LCP/INP/CLS/TTFB) Gauge/Bar/Line charts (replaces query-ignoring `/dashboards/web-rum`) |

*(Note: `/dashboard?q=...` remains backward-compatible and delegates to the same `SRQL.ResultViewer` + `SRQL.ResultDetailModal` engine, or seamlessly routes metric queries to `/observability/metrics`.)*

#### Tier 3: Upgrade Existing Domain Pages to Honor `?q=` (27 entities)

These existing pages currently ignore `?q=` (or only partially handle it) and MUST be upgraded to execute and display the submitted SRQL query cleanly using `SRQLPage` + `SRQL.ResultViewer` / domain presenters:

- **Security (`/security` & `/security/threat-intel`) -- 5 entities**:
  - `SecurityFindings` (`security_findings` + 3 aliases) -> `/security?tab=findings&q=...`
  - `ScanActivity` (`scan_activity` + 3 aliases) -> `/security?tab=scans&q=...`
  - `DnsActivity` (`dns_activity` + 4 aliases) -> `/security?tab=dns&q=...`
  - `SecurityEvents` (`security_events`) -> `/security?tab=audit&q=...` (fixes missing `route:`)
  - `ThreatIntelMatches` (`threat_intel_matches` + 3 aliases) -> `/security/threat-intel?q=...`
- **MTR Diagnostics (`/diagnostics/mtr`) -- 2 entities**:
  - `MtrTraces` (`mtr_traces`), `MtrHops` (`mtr_hops`, `mtr_hop_stats`) -> wire `?q=` parameter execution & hop-latency charts (`DiagnosticsLive.Mtr` currently has `reads_q=False`!)
- **Device Deduplication (`/devices/deduplication`) -- 1 entity**:
  - `DeduplicationTasks` (`deduplication_tasks` + 3 aliases) -> honor `?q=` in `DeduplicationLive.Index`
- **WiFi Fleet (`/devices/wifi`) -- 7 entities**:
  - `WifiSites`, `WifiSiteSnapshots`, `WifiAccessPoints`, `WifiControllers`, `WifiRadiusGroups`, `WifiFleetHistory`, `WifiSiteReferences` (with all 19 Rust aliases) -> verify every WiFi entity executes `?q=` in `DeviceLive.Wifi` with RF/client/history charts and structured detail modal
- **Field Surveys (`/spatial/field-surveys`) -- 7 entities**:
  - `FieldSurveySessions`, `FieldSurveyRasters`, `FieldSurveyArtifacts`, `FieldSurveyRfObservations`, `FieldSurveyPoseSamples`, `FieldSurveyRfPoseMatches`, `FieldSurveySpectrumObservations` (with all 24 Rust aliases) -> upgrade `SpatialLive.FieldSurveyReview` (or query drawer on `/spatial/field-surveys`) to honor `?q=` and render RSSI/spectrum/coverage visualizations without raw JSON
- **Network Sweeps & Composite Checks (`/settings/networks`, `/settings/networks/composite-checks`) -- 7 entities**:
  - `SweepGroups`, `SweepProfiles`, `SweepExecutions`, `SweepResults`, `SweepCoverage`, `DeviceSweepOverlap` (moves the 3 misrouted sweep entities OFF `/devices`!) -> `/settings/networks?tab=...&q=...` with coverage/overlap Bar & Gauge visualizations
  - `CompositeResults` (`composite_results` + 2 aliases) -> `/settings/networks/composite-checks?q=...`
- **Add-on & Plugin Fleet (`/settings/agents/addons/fleet`, `/settings/agents/plugins`) -- 3 entities**:
  - `AddonFleet` (`addon_fleet`, `addon_fleets`) -> `/settings/agents/addons/fleet?q=...`
  - `AddonStatuses` (`addon_statuses`, `addon_status`) -> `/settings/agents/addons/fleet?tab=statuses&q=...` (fixes missing `route:`)
  - `PluginFleet` (`plugin_fleet`, `plugin_fleets`) -> `/settings/agents/plugins?q=...` (fixes missing `route:`)

*(Total Tier 3: 5 + 2 + 1 + 7 + 7 + 7 + 3 = 32 entities -- Wait: 23 + 14 + 32 = 69 entities; remaining 29 entities in Tier 4!)*

#### Tier 4: New Dedicated Views & Structured `/explore` Domain Presenters (29 entities)

| Domain Surface | Route | Entities Covered (29 total) | Key Visualizations & UX |
|---|---|---|---|
| **Virtualization Explorer** | `/inventory/virtualization` | `VirtualizationClusters`, `VirtualizationHosts`, `VirtualizationGuests` (`vms`, `containers`), `VirtualizationDatastores`, `VirtualizationHostDisks`, `VirtualizationNetworkInterfaces`, `VirtualizationStorageSystems` (`ceph`) (7 entities) | Entity tab switcher; CPU/Memory/Storage capacity Gauges & Bars; host-to-guest clickable drilldowns; clickable detail modal with zero raw JSON |
| **Endpoint Software & Vulnerability Explorer** | `/inventory/software` | `EndpointPackages`, `EndpointPackageCatalog`, `EndpointInventoryScans` (`endpoint_inventory_status`), `EndpointVulnerabilityAssessments` (4 entities) | Replaces query-ignoring `/dashboards/endpoint-inventory` for SRQL queries; Severity & KEV Bar/Stat cards, CVSS distribution, package-to-device links, clickable CVE/package modal |
| **Horizon Internet Intelligence Explorer** | `/observability/horizon` | `HorizonOutages`, `HorizonBgp`, `HorizonZombies`, `HorizonPaths`, `HorizonIspAccountability` (5 entities) | Fixes all 5 missing `route:` entries; Outage/BGP timeline & ISP accountability Bar/Stat charts; clickable detail modal |
| **Identity & Audit Explorer** | `/devices/identity` | `MergeAudit`, `DeviceRevivalAudit`, `DeviceIdentifiers`, `DeviceAvailabilityHistory`, `SourceFactDisagreements`, `IdentityReconciliationRuns`, `IdentityEvidenceEdges`, `IdentityDecisions` (8 entities) | Removes all 6 misrouted identity/audit entities from `/devices` and adds the 2 missing entities; timeline/decision-confidence Stat/Bar summaries + clickable audit modal |
| **Observability Service Catalog** | `/observability/traces` (`tab=services`) or `/observability/services` | `OtelServices` (1 entity) | Signal-scoped service health cards & signal coverage badges (respecting `EntityAccess` permitted signals) |
| **Topology Graph Query View** | `/explore` (`view=graph`) with "Open in Atlas" link to `/topology` | `DeviceGraph`, `GraphDql` (`graph`, `graph_dql`) (2 entities) | Structured node/edge inspector & mini-graph summary instead of raw JSON adjacency dumps |
| **Cases & Recommendations Explorer** | `/explore` (`view=cases` / `view=recommendations`) | `Cases`, `Recommendations` (2 entities) | Severity/priority stat cards, actionable recommendation cards, clickable detail modal |

Total accounted for: **23 (Tier 1) + 14 (Tier 2) + 32 (Tier 3) + 29 (Tier 4) = 98 of 98 Rust SRQL `Entity` variants**.

### Decision 5: API-First Catalog and `viz` Contract

Per repository API-first policy:
- Extend `GET /api/srql/catalog` (`Catalog.structured/0`) so every entity object includes:
  - `"aliases"` -- sorted list of accepted parser aliases
  - `"route"` & `"route_params"` -- non-null canonical target route
  - `"view_family"` -- presenter family string (`"metric"`, `"virtualization"`, `"software_vuln"`, `"horizon"`, `"audit_identity"`, `"security"`, `"sweep"`, `"graph"`, `"dedicated"`, `"generic"`)
  - `"default_visualization"` -- `"auto_metric" | "line" | "bar" | "gauge" | "stat_cards" | "table"`
  - `"supported_shapes"` -- `["rows"]`, `["rows", "downsample"]`, or `["rows", "stats", "downsample"]`
- Extend `/api/srql/query` response `"viz"` metadata with `"query_shape"` (`"rows" | "stats" | "downsample"`) and `"recommended_chart"` (`"gauge" | "bar" | "line" | "stat_cards" | "none"`) computed by shared backend logic so Web, Mobile, CLI, and MCP render identical visual defaults.

## Risks / Trade-offs

- **Risk**: Large surface area (98 entities, 30+ LiveViews) could stall if built as one monolithic PR.
  - **Mitigation**: Strict 6-phase incremental delivery in `tasks.md`. Phase 1 (Parity + Universal Routing + `/explore` fallback) immediately eliminates every misrouted query and broken alias in one focused slice; Phase 2-6 progressively upgrade domain views and retire legacy raw tables.
- **Risk**: Existing tests or bookmarks rely on `/dashboard?q=...` or old `Catalog.entity/1` routes.
  - **Mitigation**: Keep `/dashboard?q=...` working via the shared `ResultViewer` (or transparent handoff to `/explore`), keep all existing URL routes alive, and update affected route tests alongside each phase.
- **Risk**: Adding `?q=` support to pages that currently load data via Ash directly (e.g., `/security`, `/settings/agents/addons/fleet`) could bypass RBAC or StarRocks availability gates.
  - **Mitigation**: Every `?q=`-enabled page executes queries through `SRQLPage` -> `ServiceRadarWebNG.SRQL` -> `SRQL.EntityAccess.authorize_signals/3`, inheriting the exact RBAC and StarRocks `{:error, :starrocks_required}` handling uniformly.
- **Risk**: Auto-charting every metric query could cause extra database load if every table load fires N history queries.
  - **Mitigation**: Top-level summary visualizations derive directly from the already-fetched SRQL result rows (zero extra DB queries); async per-series history fetches run **only on demand** when the user clicks a row to open the Metric Details modal.

## Migration Plan

1. **Phase 1**: Export Rust parser entity/alias registry, complete `SRQL.Catalog` (all 98 entities + all ~210 aliases), add `SrqlCatalogParityTest`, fix all 4 trapping `srql_submit` handlers, add query-shape-aware routing (`:stats`/`:downsample` -> `/explore`), and ship `/explore` backed by the shared `SRQL.ResultPresenter` + `SRQL.ResultViewer` + `SRQL.ResultDetailModal`.
2. **Phase 2**: Unify all 11 metric entities + `rum` + `slo_evaluations` + `capacity_forecasts` on the Metric Explorer / shared chart engine; retire all remaining `<.srql_results_table>` call sites (`device_live/metric_section_components.ex`, etc.) and eliminate raw `Jason.encode!` leaks in primary detail views (`log_live/show.ex`, `event_live/show.ex`, `settings/audit_live/*`, etc.).
3. **Phase 3**: Upgrade Tier 3 existing domain pages (`/security`, `/security/threat-intel`, `/diagnostics/mtr`, `/devices/deduplication`, `/devices/wifi`, `/spatial/field-surveys`, `/settings/networks`, `/settings/networks/composite-checks`, `/settings/agents/addons/fleet`, `/settings/agents/plugins`) to honor `?q=`.
4. **Phase 4**: Build Tier 4 dedicated views (`/inventory/virtualization`, `/inventory/software`, `/observability/horizon`, `/devices/identity`, `otel_services`, `device_graph`/`graph`, `cases`/`recommendations`).
5. **Phase 5**: Expose extended API-first metadata in `GET /api/srql/catalog` & `/api/srql/query` `viz`, run full 98-entity cross-page routing + Playwright visual regression audit, and archive the OpenSpec change.

## Open Questions

- Should `/dashboard?q=...` stay at `/dashboard?q=...` (rendering the shared `ResultViewer`) or redirect to a dedicated `/explore?q=...` URL when `q` is present? (Default recommendation in this proposal: add `/explore` as the canonical universal explorer route for `stats:`, `bucket:`, and generic/graph/provider queries, and have `/dashboard?q=...` render the exact same `ResultViewer` component so existing `/dashboard?q=...` links never break.)
- For `AuthoredDashboardLive.Show` (`/dashboards/:slug`), should the topbar SRQL input remain hidden or become a live cross-routing query bar that navigates away to the queried entity? (Default recommendation: expose the standard topbar SRQL input wired to `SRQLPage` so users can jump from any authored dashboard to any SRQL query seamlessly.)
