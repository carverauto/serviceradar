## 1. Traffic Accounting & 95th-Percentile Billing
- [ ] 1.1 Create migrations and Ash resources for `platform.billing_accounts`, `platform.billing_port_members`, and `platform.billing_periods` (including `observed_bucket_count`, `expected_bucket_count`, `incomplete_bucket_count`, `statement_artifact_ref`, `statement_sha256`, `max_in_out_5m` / `combined_5m` / `in_only_5m` / `out_only_5m`, commitment/CDR, and immutable period finalization).
- [ ] 1.2 Implement identical deterministic 95th-percentile calculations (per-port mean bps per aligned 5-minute UTC bucket via `AVG` or counter delta `* 8 / 300s` first, sum across member ports per bucket excluding zero-member buckets and treating missing members in partial buckets as `0 bps` with completeness counts, directional selection, then exact discrete nearest-rank `ceil(0.95 * N)` via `percentile_disc(0.95)` in CNPG and exact sorted-bucket rank in StarRocks; forbidding `percentile_cont` and `percentile_approx`), total transfer, commitment overage, and 12-period historical comparisons against both StarRocks and CNPG with cross-backend parity tests.
- [ ] 1.3 Expose shared domain services and RBAC-protected HTTP/JSON APIs (registered in `NarrowScopes`) for traffic billing account CRUD, port membership management, period finalization/reads, aggregated multi-port backbone capacity (`Now`, `Avg`, `Max`, `95th`, `Total`), and dual-axis interface traffic + packet errors/discards analytics, consumed by LiveView charts and Dashboard SDK widgets.

## 2. Datacenter Power, 3-Phase UPS/PDU Telemetry & Power Billing
- [ ] 2.1 Implement SNMP walkers for `UPS-MIB` (RFC 1628) and vendor 3-phase UPS/PDU MIBs (APC, Eaton, Vertiv, Raritan) publishing all power/phase/battery/kW/kWh metrics through NATS JetStream and `event_writer`.
- [ ] 2.2 Create migrations and Ash resources for `platform.power_topology_edges` (`utility_meter -> ups -> ats -> busway -> pdu -> rack_outlet`) and `platform.power_billing_accounts` (kWh energy and peak kW demand per rack/suite/colocation feed), backed by shared domain services and RBAC-protected HTTP/JSON APIs (registered in `NarrowScopes`) for managing power topology edges, managing power billing accounts, querying device 3-phase power telemetry, and computing/finalizing power billing periods.
- [ ] 2.3 Build Device Power Overview UI (3-phase UPS input, rectifier, DC bus, inverter, bypass, battery runtime, and 3-phase output readings) and Power Billing UI backed by the shared domain services and HTTP APIs from 2.2.

## 3. Branded PDF Statements & Rich HTML Alert Emails
- [ ] 3.1 Implement deterministic vector-chart PDF statement renderer producing branded Traffic Usage Statements and Power Usage Statements (95th-percentile / peak kW, commitment headroom, embedded vector charts with no raster-only PNG fallback, 12-period history), persisting the immutable finalized PDF artifact (`statement_artifact_ref`, verified by `statement_sha256`) at period close so historical statements remain byte-reproducible after raw telemetry expires.
- [ ] 3.2 Add on-demand PDF download and Email PDF Statement API/modal (period selector, multiple recipients, custom notes -- serving and `statement_sha256`-verifying the persisted immutable artifact for finalized periods) plus automated period-close scheduled email dispatch.
- [ ] 3.3 Upgrade HTML alert email templates to embed inline metric sparkline/trend charts (e.g., optical power breach) and highlighted syslog match context (e.g., BGP reset log lines).

## 4. SRQL & Observium-Parity Dashboard SDK Pack
- [ ] 4.1 Add SRQL entities (`in:billing_accounts`, `in:billing_periods`, `in:power_topology`, `in:power_metrics`) in `rust/srql` and `srql/catalog.ex`.
- [ ] 4.2 Author and publish the Observium-parity Dashboard SDK packages using `@carverauto/serviceradar-dashboard-sdk`:
  - `backbone-capacity-and-noc` (aggregated backbone capacity, dual-axis traffic/errors, sensor tiles & arc gauges)
  - `datacenter-power-netmap` (dark-mode end-to-end utility -> UPS -> ATS -> busway -> PDU -> rack outlet flow map)
  - `fibre-optical-access-map` (OLT subscriber receive-power thresholds mapped across geographic access districts)
- [ ] 4.3 Add unit, integration, PDF golden-output, and end-to-end API/UI tests using synthetic fixtures.
