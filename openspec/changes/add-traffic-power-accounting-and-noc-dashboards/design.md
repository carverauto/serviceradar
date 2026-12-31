## Context
Proposals 1 through 4 establish georeferenced devices + Backbone NetMap, native Chasm NCM, Optical DOM + Hardware Health, and Routing/L2 Observability. Proposal 5 completes the remaining Observium capabilities: commercial-grade 95th-percentile traffic billing, aggregated backbone capacity & dual-axis error charts, 3-phase UPS/PDU power topology & kWh/kW billing, branded PDF statement generation + email delivery, inline-graph HTML alerts, and the turnkey Observium-parity Dashboard SDK pack.

## Goals / Non-Goals
- Goals:
  - Compute reproducible, auditable 95th-percentile billing and kWh/kW power statements directly from the active telemetry store (StarRocks when enabled, CNPG otherwise) with finalized immutable period snapshots.
  - Keep all UPS/PDU/power-meter metrics strictly JetStream-first (`event_writer` -> StarRocks/CNPG).
  - Render self-contained branded PDF statements server-side without requiring headless Chromium on every pod (or via deterministic SVG-to-PDF / Typst / pure-Rust PDF rendering pipeline).
  - Package the rich NOC visualizations (Backbone Capacity, Sensor Tiles & Arc Gauges, Fibre Access Optical Power Map, Datacentre Power NetMap) as canonical `@carverauto/serviceradar-dashboard-sdk` packages so customers can clone and customize them.
- Non-Goals:
  - Payment processing, invoicing ledger accounting, or ERP/Stripe integration; ServiceRadar generates usage statements and webhooks/emails for finance systems.

## Decisions
- Decision: Finalize closed billing periods into immutable `platform.billing_periods` rows storing computed `p95_in_bps`, `p95_out_bps`, `p95_billable_bps`, `total_in_bytes`, `total_out_bytes`, `peak_kw`, `total_kwh`, `overage_bps`/`overage_kw`, `calculation_method`, and `statement_sha256`.
  - Rationale: Telemetry retention rollups can expire raw 5-minute samples after 90 days while finalized 12-period billing history remains permanently auditable and reproducible.
- Decision: Use a deterministic Rust/SVG-to-PDF renderer (or Typst/printpdf NIF/worker) to generate self-contained branded PDF statements with vector charts rather than running a heavyweight browser fleet inside `web-ng`.
  - Rationale: Predictable memory, sub-second PDF generation, deterministic golden-test snapshots, and zero Chromium sandbox/attack-surface inside core pods.
- Decision: Model datacenter power chains (`utility_meter -> ups -> ats -> busway -> pdu -> rack_outlet -> device`) in `platform.power_topology_edges` (and Dgraph projection when enabled) so both the Datacentre Power NetMap and causal root-cause analysis can trace power outages to affected switches/servers.
  - Rationale: Connects Observium-style power topology directly into ServiceRadar's causal engine.

## Risks / Trade-offs
- 95th-percentile calculation differences across carriers (max-of-in-out vs combined in+out vs per-sample 5-min average) -> Make `calculation_method` (`max_in_out_5m`, `combined_5m`, `in_only_5m`, `out_only_5m`) explicit per billing account and printed on every statement.
- StarRocks vs CNPG percentile query syntax -> Implement `percentile_cont(0.95)` in CNPG and `percentile_approx` / exact `percentile_disc` in StarRocks behind the unified accounting service with parity tests.

## Migration Plan
1. Add CNPG billing & power schema (`billing_accounts`, `billing_port_members`, `billing_periods`, `power_topology_edges`, `power_billing_accounts`).
2. Add SNMP `UPS-MIB` / PDU walkers emitting JetStream power metrics + `event_writer` persistence.
3. Implement 95th-percentile / power accounting engine, aggregated backbone capacity & dual-axis traffic/error analytics APIs, and PDF statement renderer + email scheduler.
4. Build LiveView accounting/power pages, inline-graph HTML notification templates, and the `@carverauto/serviceradar-dashboard-sdk` NOC Dashboard Pack.
