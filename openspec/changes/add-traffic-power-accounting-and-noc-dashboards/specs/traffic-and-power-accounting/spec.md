## ADDED Requirements

### Requirement: 95th-Percentile Traffic Billing and Historical Period Accounting
The system SHALL expose shared domain services and authenticated, RBAC-protected HTTP/JSON APIs (registered in `NarrowScopes`) to manage traffic billing accounts, member ports, and billing period finalization, SHALL compute 95th-percentile throughput, commitment headroom/overage, and total bytes transferred across single or aggregated member ports using one exact deterministic convention reproduced identically in both StarRocks (when enabled) and CNPG (when StarRocks is disabled), and SHALL finalize closed billing cycles into immutable `platform.billing_periods` records for current and 12-period historical transfer comparisons in both API and UI.
Both backends MUST execute the exact 4-step algorithm: (1) compute each member port's mean bit rate per aligned 5-minute UTC bucket (`AVG(in_bps)` / `AVG(out_bps)` or counter delta `* 8 / 300s`, never summing raw samples within a port-bucket), (2) sum those per-port 5-minute mean rates across member ports per aligned 5-minute UTC bucket, excluding zero-member buckets from `N` while recording `observed_bucket_count` and `expected_bucket_count`, and treating missing members in partially observed buckets as `0 bps` while recording `incomplete_bucket_count`, (3) apply directional selection per 5-minute bucket (`max_in_out_5m`, `combined_5m`, `in_only_5m`, `out_only_5m`), and (4) take the exact discrete nearest-rank 95th percentile at 1-based sorted rank `ceil(0.95 * N)` (`percentile_disc(0.95)` in CNPG and exact sorted-bucket rank in StarRocks). `percentile_cont` and `percentile_approx` MUST NOT be used.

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
The system SHALL collect 3-phase UPS and rack PDU telemetry (input phases, rectifier, DC bus, inverter, bypass, battery runtime/charge, 3-phase output load, kW demand, and kWh energy) over SNMP into NATS JetStream and `event_writer`, SHALL expose shared domain services and authenticated, RBAC-protected HTTP/JSON APIs (registered in `NarrowScopes`) to manage power distribution edges (`platform.power_topology_edges`), manage power billing accounts (`platform.power_billing_accounts`), and compute/finalize per-rack/suite/colocation kWh energy and peak kW demand billing, and SHALL render Device Power Overview and Power Billing LiveView UIs on top of those shared services and APIs.

#### Scenario: 3-phase UPS power path rendered on Device Power Overview
- **GIVEN** an APC/Eaton 3-phase UPS polled via `UPS-MIB` and vendor power OIDs
- **WHEN** an operator opens the Device Power tab or queries `GET /api/v1/devices/:uid/power`
- **THEN** active input phases, rectifier, DC bus, inverter, bypass, battery runtime, and 3-phase output load readings are returned and rendered

#### Scenario: Operator manages power topology edges and computes power billing via API
- **GIVEN** an authenticated operator with accounting permissions
- **WHEN** the operator creates `utility_meter -> ups -> pdu -> rack_outlet` edges via `/api/v1/power/topology/edges`, registers a colocation feed account via `/api/v1/power/billing-accounts`, and queries or finalizes its period via `/api/v1/power/billing-accounts/:id/periods`
- **THEN** the shared domain service persists the topology edges and billing account under RBAC enforcement, computes peak kW demand and total kWh from the active telemetry store, and returns the period summary identically to API and LiveView consumers

### Requirement: Branded PDF Usage Statements, Scheduled Dispatch, and Inline-Graph Alert Emails
The system SHALL generate self-contained branded PDF Traffic Usage Statements and Power Usage Statements containing embedded vector charts (with no raster-only PNG chart fallback), 95th-percentile or peak kW summaries, and 12-period history, SHALL persist each finalized period's immutable vector-chart PDF artifact (referenced by `statement_artifact_ref` and verified by `statement_sha256` on `platform.billing_periods`) at period close so historical statements remain byte-reproducible after raw telemetry retention expires, SHALL support both on-demand download/email dispatch (with period selection, multiple recipients, and custom notes) and automated period-close email delivery, and SHALL support HTML alert emails embedding inline metric graphs and highlighted syslog match context.

#### Scenario: Operator emails finalized traffic PDF statement after raw telemetry retention expires
- **GIVEN** a finalized billing period for account `Transit-Customer-A` with a persisted immutable vector-chart PDF artifact at `statement_artifact_ref` and digest `statement_sha256`, whose underlying 5-minute raw telemetry samples have aged out past retention
- **WHEN** an operator submits `POST /api/v1/accounting/billing-periods/:id/email-statement` with two recipient emails and a custom note
- **THEN** the system retrieves the persisted vector-chart PDF artifact from `statement_artifact_ref`, verifies its digest equals `statement_sha256`, dispatches the byte-identical branded PDF statement without re-querying expired raw telemetry, and records an audit delivery event
