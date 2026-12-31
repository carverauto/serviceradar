## ADDED Requirements

### Requirement: 95th-Percentile Traffic Billing and Historical Period Accounting
The system SHALL compute 95th-percentile throughput, commitment headroom/overage, and total bytes transferred across single or aggregated member ports using one exact deterministic convention reproduced identically in both StarRocks (when enabled) and CNPG (when StarRocks is disabled), finalize closed billing cycles into immutable `platform.billing_periods` records, and expose authenticated HTTP/JSON APIs and UI for current and 12-period historical transfer comparisons.
Both backends MUST execute the exact 3-step algorithm: (1) sum member ports per 5-minute bucket first, (2) apply directional selection per 5-minute bucket (`max_in_out_5m`, `combined_5m`, `in_only_5m`, `out_only_5m`), and (3) take the exact discrete nearest-rank 95th percentile at 1-based sorted rank `ceil(0.95 * N)` (`percentile_disc(0.95)` in CNPG and exact sorted-bucket rank in StarRocks). `percentile_cont` and `percentile_approx` MUST NOT be used.

#### Scenario: Billing cycle finalizes deterministic 95th-percentile usage identically across backends
- **GIVEN** a billing account combining two 10G transit ports with a `5 Gbps` commitment under `max_in_out_5m` across 20 5-minute buckets where the summed member-port `max(in, out)` rate is `1 Gbps` in 19 buckets and `10 Gbps` in 1 bucket
- **WHEN** the monthly billing period closes on either CNPG or StarRocks
- **THEN** both backends select the exact discrete nearest-rank sample at index `ceil(0.95 * 20) = 19` yielding `p95_billable_bps = 1_000_000_000` (and `overage_bps = 0`)
- **AND** Core persists an immutable `platform.billing_periods` snapshot recording `p95_billable_bps`, `total_in_bytes`, `total_out_bytes`, `overage_bps`, `calculation_method`, and `statement_sha256`

### Requirement: Aggregated Backbone Capacity and Dual-Axis Traffic/Error Analytics
The system SHALL provide multi-port aggregated throughput rollups (`Now`, `Avg`, `Max`, `95th`, `Total` per link and combined aggregate) and dual-axis interface traffic (bps) paired with packet errors and discards (err/s) via authenticated HTTP/JSON APIs, LiveView charts, and Dashboard SDK data frames.

#### Scenario: Operator inspects multi-port backbone capacity aggregate
- **GIVEN** four backbone links assigned to a backbone capacity group
- **WHEN** an operator views the Aggregated Backbone Capacity graph or calls `GET /api/v1/accounting/backbone-groups/:id/series`
- **THEN** the response includes stacked inbound/outbound series and per-link plus combined `Now`, `Avg`, `Max`, `95th`, and `Total` transfer metrics

### Requirement: Datacenter 3-Phase UPS/PDU Power Telemetry and Power Billing
The system SHALL collect 3-phase UPS and rack PDU telemetry (input phases, rectifier, DC bus, inverter, bypass, battery runtime/charge, 3-phase output load, kW demand, and kWh energy) over SNMP into NATS JetStream and `event_writer`, persist power distribution chains in `platform.power_topology_edges`, and compute per-rack/suite/colocation kWh energy and peak kW demand billing in `platform.power_billing_accounts`.

#### Scenario: 3-phase UPS power path rendered on Device Power Overview
- **GIVEN** an APC/Eaton 3-phase UPS polled via `UPS-MIB` and vendor power OIDs
- **WHEN** an operator opens the Device Power tab or queries `GET /api/v1/devices/:uid/power`
- **THEN** active input phases, rectifier, DC bus, inverter, bypass, battery runtime, and 3-phase output load readings are returned and rendered

### Requirement: Branded PDF Usage Statements, Scheduled Dispatch, and Inline-Graph Alert Emails
The system SHALL generate self-contained branded PDF Traffic Usage Statements and Power Usage Statements containing embedded vector charts (with no raster-only PNG chart fallback), 95th-percentile or peak kW summaries, and 12-period history, SHALL support both on-demand download/email dispatch (with period selection, multiple recipients, and custom notes) and automated period-close email delivery, and SHALL support HTML alert emails embedding inline metric graphs and highlighted syslog match context.

#### Scenario: Operator emails finalized traffic PDF statement to customer recipients
- **GIVEN** a finalized billing period for account `Transit-Customer-A`
- **WHEN** an operator submits `POST /api/v1/accounting/billing-periods/:id/email-statement` with two recipient emails and a custom note
- **THEN** the system renders the branded PDF statement with embedded vector usage charts and 12-period table, dispatches the email, and records an audit delivery event
