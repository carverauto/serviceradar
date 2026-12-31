## ADDED Requirements

### Requirement: 95th-Percentile Traffic Billing and Historical Period Accounting
Shared services and authenticated RBAC HTTP/JSON APIs in `NarrowScopes` SHALL manage accounts, member ports and finalization. Closed periods MUST be immutable `platform.billing_periods` records with p95 throughput, commitment headroom/overage and transferred bytes for one or more ports. API and UI MUST compare current transfers with 12 prior periods.

#### Scenario: Finalized comparisons
- **WHEN** an operator compares a closed period in the UI and API
- **THEN** both return the same immutable transfer totals

### Requirement: Five-Minute Traffic Bucket Coverage
For each aligned five-minute UTC bucket both backends SHALL average each port's `in_bps` and `out_bps` samples separately or use counter delta times 8 divided by 300 seconds, never summing raw rates. They MUST sum port means by direction, count missing members as zero, exclude empty buckets from N and record `observed_bucket_count`, `expected_bucket_count` and `incomplete_bucket_count`.

#### Scenario: Partial coverage
- **WHEN** only one of two ports reports in a bucket
- **THEN** its mean rates supply the totals and the bucket counts as observed and incomplete

### Requirement: Exact Discrete Traffic Percentile
After aggregation both backends SHALL apply `max_in_out_5m`, `combined_5m`, `in_only_5m` or `out_only_5m` per bucket and select one-based sorted rank `ceil(0.95 * N)` identically. StarRocks when enabled MUST use exact sorted rank and CNPG otherwise MUST use `percentile_disc(0.95)`. Neither may use `percentile_cont` or `percentile_approx`.

#### Scenario: Billing cycle finalizes deterministic 95th-percentile usage identically across backends
- **GIVEN** a billing account created via the accounting HTTP API combining two 10G transit ports with a `5 Gbps` commitment under `max_in_out_5m`, where port 1 is polled every 1 minute (5 samples per bucket) and port 2 every 5 minutes (1 sample per bucket), yielding 20 observed aligned 5-minute UTC buckets (plus 1 zero-member bucket excluded and 1 partial bucket where port 2 is missing) whose summed per-port mean `max(in, out)` rate is `1 Gbps` in 19 buckets and `10 Gbps` in 1 bucket
- **WHEN** the monthly billing period closes on either CNPG or StarRocks
- **THEN** both backends compute per-port 5-minute mean rates without 5x sampling inflation, exclude the zero-member bucket, treat the missing member in the partial bucket as `0 bps`, and select the exact discrete nearest-rank sample at index `ceil(0.95 * 20) = 19` yielding `p95_billable_bps = 1_000_000_000` (and `overage_bps = 0`)
- **AND** Core persists an immutable `platform.billing_periods` snapshot recording `p95_billable_bps`, `total_in_bytes`, `total_out_bytes`, `overage_bps`, `calculation_method`, `observed_bucket_count: 20`, `expected_bucket_count: 21`, `incomplete_bucket_count: 1`, `statement_artifact_ref`, and `statement_sha256`

### Requirement: Aggregated Backbone Capacity and Dual-Axis Traffic/Error Analytics
The system SHALL provide multi-port aggregated throughput rollups (`Now`, `Avg`, `Max`, `95th`, `Total` per link and combined aggregate) and dual-axis interface traffic (bps) paired with packet errors and discards (err/s) via authenticated HTTP/JSON APIs, LiveView charts, and Dashboard SDK data frames.

#### Scenario: Operator inspects multi-port backbone capacity aggregate
- **GIVEN** four backbone links assigned to a backbone capacity group
- **WHEN** an operator views the Aggregated Backbone Capacity graph or calls `GET /api/v1/accounting/backbone-groups/:id/series`
- **THEN** the response includes stacked inbound/outbound series and per-link plus combined `Now`, `Avg`, `Max`, `95th`, and `Total` transfer metrics

### Requirement: Datacenter 3-Phase UPS/PDU Power Telemetry and Power Billing
The system SHALL collect three-phase UPS and rack PDU telemetry (input phases, rectifier, DC bus, inverter, bypass, battery runtime/charge, three-phase output load, kW demand and kWh energy) over SNMP through NATS JetStream and `event_writer`. Device Power Overview SHALL use shared domain services and authenticated RBAC HTTP/JSON APIs.

#### Scenario: 3-phase UPS power path rendered on Device Power Overview
- **GIVEN** an APC/Eaton 3-phase UPS polled via `UPS-MIB` and vendor power OIDs
- **WHEN** an operator opens the Device Power tab or queries `GET /api/v1/devices/:uid/power`
- **THEN** active input phases, rectifier, DC bus, inverter, bypass, battery runtime, and 3-phase output load readings are returned and rendered

### Requirement: Power Topology and Billing API
Shared services and authenticated RBAC HTTP/JSON APIs registered in `NarrowScopes` SHALL manage `platform.power_topology_edges` and `platform.power_billing_accounts` and compute and finalize kWh energy and peak kW demand billing per rack, suite or colocation. Device Power Overview and Power Billing LiveViews MUST use these services and APIs.

#### Scenario: Operator manages power topology edges and computes power billing via API
- **GIVEN** an authenticated operator with accounting permissions
- **WHEN** the operator creates `utility_meter -> ups -> pdu -> rack_outlet` edges via `/api/v1/power/topology/edges`, registers a colocation feed account via `/api/v1/power/billing-accounts`, and queries or finalizes its period via `/api/v1/power/billing-accounts/:id/periods`
- **THEN** the shared domain service persists the topology edges and billing account under RBAC enforcement, computes peak kW demand and total kWh from the active telemetry store, and returns the period summary identically to API and LiveView consumers

### Requirement: Branded PDF Usage Statements
Traffic and power statements SHALL be self-contained branded PDFs with embedded vector charts (no raster fallback), p95 or peak kW summaries and 12-period history. At close the system MUST retain immutable PDF bytes linked by `platform.billing_periods.statement_artifact_ref` and verified by `statement_sha256` beyond raw telemetry retention.

#### Scenario: Period close
- **WHEN** a period is finalized
- **THEN** the stored PDF contains vector charts and its digest matches the period record

### Requirement: Statement Dispatch and Inline-Graph Alert Emails
The system SHALL support on-demand period selection, PDF download and email to multiple recipients with custom notes, automated period-close email delivery and HTML alert emails with inline metric graphs and highlighted syslog match context.

#### Scenario: Operator emails finalized traffic PDF statement after raw telemetry retention expires
- **GIVEN** a finalized billing period for account `Transit-Customer-A` with a persisted immutable vector-chart PDF artifact at `statement_artifact_ref` and digest `statement_sha256`, whose underlying 5-minute raw telemetry samples have aged out past retention
- **WHEN** an operator submits `POST /api/v1/accounting/billing-periods/:id/email-statement` with two recipient emails and a custom note
- **THEN** the system retrieves the persisted vector-chart PDF artifact from `statement_artifact_ref`, verifies its digest equals `statement_sha256`, dispatches the byte-identical branded PDF statement without re-querying expired raw telemetry, and records an audit delivery event
