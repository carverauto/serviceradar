## ADDED Requirements

### Requirement: Unified SRQL Query Explorer and Dedicated Domain Views
The web UI MUST provide a unified SRQL Query Explorer (`/explore`, with `/dashboard?q=...` delegating to the same shared viewer) and dedicated `?q=`-aware domain views covering all 98 SRQL entities so that every valid query lands on a purpose-built, readable surface.

Dedicated domain views MUST cover Virtualization (`/inventory/virtualization`), Endpoint Software and Vulnerabilities (`/inventory/software`), Horizon Internet Intelligence (`/observability/horizon`), Identity and Audit (`/devices/identity`), Unified Metrics (`/observability/metrics`), Security (`/security`, `/security/threat-intel`), MTR Diagnostics (`/diagnostics/mtr`), Network Sweeps (`/settings/networks`), and Add-on/Plugin Fleets (`/settings/agents/addons/fleet`, `/settings/agents/plugins`).

#### Scenario: Querying virtualization guests from any page opens Virtualization Explorer
- **WHEN** an operator submits `in:vms` or `in:virtualization_hosts` from `/devices`
- **THEN** the UI navigates to `/inventory/virtualization?q=...` and displays structured virtualization rows with CPU, memory, and storage utilization visualizations

#### Scenario: Querying identity audit entities no longer dumps blank rows on Devices
- **WHEN** an operator submits `in:merge_audit` or `in:device_revival_audit`
- **THEN** the UI navigates to `/devices/identity?q=...` and displays structured audit columns and timelines instead of rendering blank rows in `DeviceLive.Index`

#### Scenario: Existing `/dashboard?q=...` links remain functional
- **WHEN** an operator opens a bookmarked `/dashboard?q=in:timeseries_metrics metric_type:gnmi time:last_15m` URL
- **THEN** the page renders the shared `SRQL.ResultViewer` with compact columns, visualizations, and clickable Metric Details modal

### Requirement: Zero Raw JSON in SRQL Result Tables and Primary Detail Modals
SRQL result tables and primary record or metric detail modals MUST NOT render raw JSON strings (`{...}` or `[...]`) or unformatted `Jason.encode!` dumps.

Nested maps, lists, and JSON-encoded metadata or tag strings MUST be recursively decoded and rendered as humanized key-value pairs, semantic badges, compact chips, formatted units, and clickable entity links. Diagnostic entities (`logs`, `events`, `security_events`) MAY offer a collapsed-by-default raw payload disclosure inside the detail view for low-level debugging, but MUST render structured humanized fields as the primary view.

#### Scenario: Metric metadata and tags render as structured labels instead of JSON
- **WHEN** a `timeseries_metrics` row contains JSON strings in `metadata` and `tags` (such as `schema`, `kind`, `temporality`, and `interface`)
- **THEN** the table displays concise humanized context chips and the Metric Details modal displays structured key-value sections with zero raw JSON braces or escaped quotes

#### Scenario: Legacy `<.srql_results_table>` raw dump is retired
- **WHEN** any LiveView renders generic or metric SRQL query results (including device metric sections and `/explore`)
- **THEN** it uses the shared `SRQL.ResultViewer` component rather than raw key/value string dumps

### Requirement: Automatic Empty and Placeholder Column Omission
SRQL result tables MUST automatically omit any column whose values across all displayed rows are empty (`nil`, `""`, `{}`, `[]`) or placeholder `"unknown"` values on optional identifier columns (`agent_id`, `gateway_id`, `if_index`, `partition`, `source`, `poller_id`), while strictly preserving genuine numeric `0`/`0.0` and boolean `false` values.

Tables MUST fit cleanly inside standard desktop viewports (`>= 1280px`) without forced horizontal scrolling on primary columns, folding secondary attributes into the clickable detail modal.

#### Scenario: Empty and placeholder columns are dropped without hiding zero values
- **WHEN** a `timeseries_metrics` result set has empty `agent_id` and `if_index`, `"unknown"` in `gateway_id`, and numeric `0` in `value` and `is_delta`
- **THEN** `agent_id`, `if_index`, and `gateway_id` are omitted from the rendered table while genuine `0` metric values remain visible

### Requirement: Automatic Visualizations for Metric, Downsample, and Stats Queries
The web UI MUST automatically render appropriate visual charts (`<.dashboard_panel_chart>` or KPI stat strips) for every metric entity query (all 11 metric entities plus `rum`, `slo_evaluations`, and `capacity_forecasts`), every `bucket:` downsample query, and every `stats:` aggregation query.

Chart type selection MUST match data semantics: bounded percentage/ratio/utilization single metrics default to Gauge, discrete multi-category or grouped `stats:` breakdowns default to Bar, single-row scalar `stats:` results render as KPI Stat Cards, and multi-sample time-series or `bucket:` queries default to Line/Area charts.

#### Scenario: All metric entities render summary charts and unit-formatted values
- **WHEN** an operator queries any of `otel_metrics`, `otel_metric_points`, `timeseries_metrics`, `timeseries_metric_interface_hourly`, `timeseries_metric_disk_hourly`, `snmp_metrics`, `cpu_metrics`, `memory_metrics`, `disk_metrics`, `process_metrics`, or `netperf_metrics`
- **THEN** the view renders a summary visualization derived from the result set alongside a compact unit-formatted metric table without triggering N+1 database queries

#### Scenario: Grouped stats query renders a bar chart automatically
- **WHEN** an operator runs `in:devices stats:"count() as total by vendor_name"`
- **THEN** `/explore` renders a Bar chart of counts by vendor above the compact results table

#### Scenario: Downsample query renders a time-series line chart automatically
- **WHEN** an operator runs `in:cpu_metrics time:last_6h bucket:5m agg:avg`
- **THEN** the view renders a multi-series Line chart over time above the bucketed table

### Requirement: Interactive Clickable Record and Metric Detail Modals Across All SRQL Views
Clicking any row in an SRQL result table MUST open a keyboard-accessible detail modal (`SRQL.ResultDetailModal`) tailored to the row type.

For metric rows, the modal MUST display an interactive chart with `Auto`, `Line`, `Bar`, and `Gauge` mode switching, a KPI summary strip (`Latest`, `Min`, `Avg`, `Max`, `Samples`), an on-demand asynchronous SRQL history query preserving the parent `time:` window, humanized timestamps via `<.user_time>`, clickable device/interface links, and structured metadata sections with zero raw JSON. For non-metric rows, the modal MUST display structured humanized sections, timestamps via `<.user_time>`, and clickable links to related entities.

#### Scenario: Clicking a metric row opens Metric Details modal with interactive chart and async history
- **WHEN** an operator clicks a `gnmi.interface.in_octets` row in the metric query table
- **THEN** the Metric Details modal opens with an auto-selected chart, KPI strip, `Auto / Line / Bar / Gauge` switcher, humanized metadata/tags sections, and loads matching time-series history asynchronously

#### Scenario: Switching chart visualization mode in the Metric Details modal
- **WHEN** an operator selects `Gauge`, `Bar`, or `Line` inside an open Metric Details modal
- **THEN** the chart immediately re-renders in the selected visualization mode without losing the loaded series data
