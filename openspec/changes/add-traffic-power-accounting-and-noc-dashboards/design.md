## Context
Proposals 1 through 4 establish georeferenced devices + Backbone NetMap, native Chasm NCM, Optical DOM + Hardware Health, and Routing/L2 Observability. Proposal 5 completes the remaining Observium capabilities: commercial-grade 95th-percentile traffic billing, aggregated backbone capacity & dual-axis error charts, 3-phase UPS/PDU power topology & kWh/kW billing, branded PDF statement generation + email delivery, inline-graph HTML alerts, and the turnkey Observium-parity Dashboard SDK pack.

## Goals / Non-Goals
- Goals:
  - Compute reproducible, auditable 95th-percentile billing and kWh/kW power statements directly from the active telemetry store (StarRocks when enabled, CNPG otherwise) with finalized immutable period snapshots.
  - Keep all UPS/PDU/power-meter metrics strictly JetStream-first (`event_writer` -> StarRocks/CNPG).
  - Render self-contained branded PDF statements server-side without requiring headless Chromium on every pod (or via deterministic SVG-to-PDF / Typst / pure-Rust PDF rendering pipeline).
  - Package the rich NOC visualizations (Backbone Capacity, Sensor Tiles & Arc Gauges, Fibre Access Optical Power Map, Datacentre Power NetMap) as canonical `@carverauto/serviceradar-dashboard-sdk` packages so customers can clone and customize them.
- Non-Goals:
  - Payment processing, invoicing ledger accounting, or ERP/Stripe integration; ServiceRadar generates branded PDF usage statements with on-demand and period-close email delivery.

## Decisions
- Decision: Mandate one exact deterministic 95th-percentile billing convention reproduced identically across CNPG and StarRocks:
  1. Sum member ports per 5-minute bucket first (`bucket_in_bps = SUM(in_bps)`, `bucket_out_bps = SUM(out_bps)` across all ports in `platform.billing_port_members`).
  2. Apply per-bucket directional selection according to `calculation_method` (`max_in_out_5m`: `GREATEST(bucket_in_bps, bucket_out_bps)`, `combined_5m`: `bucket_in_bps + bucket_out_bps`, `in_only_5m`: `bucket_in_bps`, `out_only_5m`: `bucket_out_bps`).
  3. Compute the exact discrete nearest-rank 95th percentile at 1-based sorted rank `ceil(0.95 * N)` over the `N` buckets (`percentile_disc(0.95)` in CNPG and exact sorted-bucket rank `ROW_NUMBER()` at `ceil(0.95 * N)` in StarRocks; `percentile_cont` and `percentile_approx` are forbidden).
  - Rationale: Eliminates cross-backend billing drift (for example, on 20 buckets with nineteen at 1 Gbps and one at 10 Gbps, both backends deterministically yield `1 Gbps` at rank `ceil(0.95 * 20) = 19` rather than `1.45 Gbps` or an approximate estimate).
- Decision: Finalize closed billing periods into immutable `platform.billing_periods` rows storing computed `p95_in_bps`, `p95_out_bps`, `p95_billable_bps`, `total_in_bytes`, `total_out_bytes`, `peak_kw`, `total_kwh`, `overage_bps`/`overage_kw`, `calculation_method`, and `statement_sha256`.
  - Rationale: Telemetry retention rollups can expire raw 5-minute samples after 90 days while finalized 12-period billing history remains permanently auditable and reproducible.
- Decision: Use a deterministic Rust/SVG-to-PDF renderer (or Typst/printpdf NIF/worker) to generate self-contained branded PDF statements with embedded vector charts (no raster-only PNG chart fallback) rather than running a heavyweight browser fleet inside `web-ng`.
  - Rationale: Predictable memory, sub-second PDF generation, crisp vector charts at any zoom/print DPI, deterministic golden-test snapshots, and zero Chromium sandbox/attack-surface inside core pods.
- Decision: Model datacenter power chains (`utility_meter -> ups -> ats -> busway -> pdu -> rack_outlet -> device`) in `platform.power_topology_edges` in CNPG so the Datacentre Power NetMap and power billing queries resolve end-to-end distribution paths directly from canonical control-plane topology state.
  - Rationale: Keeps power topology persistence simple, auditable, and directly queryable via SRQL `in:power_topology` and Dashboard SDK frames without introducing cross-subsystem graph projections.

## Risks / Trade-offs
- 95th-percentile calculation differences across carriers -> Make `calculation_method` (`max_in_out_5m`, `combined_5m`, `in_only_5m`, `out_only_5m`) explicit per billing account, enforce the single deterministic 3-step discrete nearest-rank convention (`sum member ports per 5m bucket -> apply directional selection -> exact ceil(0.95 * N) rank`), and print the method on every statement.
- StarRocks vs CNPG percentile query syntax -> Implement `percentile_disc(0.95)` in CNPG and exact sorted-bucket rank (`ceil(0.95 * N)`) in StarRocks behind the unified accounting service (forbidding `percentile_cont` and `percentile_approx`) with cross-backend parity tests asserting identical results on identical bucket fixtures.

## Migration Plan
1. Add CNPG billing & power schema (`billing_accounts`, `billing_port_members`, `billing_periods`, `power_topology_edges`, `power_billing_accounts`).
2. Add SNMP `UPS-MIB` / PDU walkers emitting JetStream power metrics + `event_writer` persistence.
3. Implement 95th-percentile / power accounting engine, aggregated backbone capacity & dual-axis traffic/error analytics APIs, and PDF statement renderer + email scheduler.
4. Build LiveView accounting/power pages, inline-graph HTML notification templates, and the `@carverauto/serviceradar-dashboard-sdk` NOC Dashboard Pack.
