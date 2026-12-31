# Change: Add 95th-Percentile Traffic Accounting, Datacenter Power Monitoring/Billing, PDF Statements, and Observium-Parity NOC Dashboards

## Why
Service providers, colocation operators, and enterprise NOCs migrating from Observium depend on 95th-percentile traffic billing with commitment tracking, aggregated multi-link backbone capacity and dual-axis traffic/error graphs, 3-phase UPS/PDU datacenter power topology and kWh/kW billing, branded PDF usage statements with automated period-close email delivery, rich HTML alert emails with inline graphs, and turnkey NOC dashboards (optical access maps, sensor tiles/arc gauges, power NetMaps). Adding these capabilities completes full feature parity with Observium while keeping ServiceRadar's JetStream-first telemetry, StarRocks/CNPG analytics, API-first architecture, and `@carverauto/serviceradar-dashboard-sdk` extensibility.

## What Changes
- Add API-first Traffic Accounting & 95th-Percentile Billing (`platform.billing_accounts`, `platform.billing_port_members`, `platform.billing_periods`) backed by shared domain services and RBAC-protected HTTP/JSON APIs (with `NarrowScopes`), using one deterministic exact discrete nearest-rank 95th-percentile convention (mean bps per port per aligned 5-minute UTC bucket first, summed across member ports with bucket-completeness audit counts, directional selection, then `ceil(0.95 * N)`), total transfer bytes, commitment headroom/overage, and 12-period historical transfer comparisons reproduced identically in StarRocks (when enabled) and CNPG.
- Add Aggregated Backbone Capacity (multi-port sum/stacked graphs with Now/Avg/Max/95th/Total summary table) and Dual-Axis Interface Traffic + Packet Errors/Discards charts via shared analytics APIs and LiveView/Dashboard SDK widgets.
- Add API-first Datacenter Power & 3-Phase UPS/PDU Telemetry (`UPS-MIB` RFC 1628, APC/Eaton/Vertiv/Raritan PDU MIBs via SNMP + JetStream `event_writer`, `platform.power_topology_edges`, `platform.power_billing_accounts`) with shared domain services and RBAC-protected HTTP/JSON APIs (registered in `NarrowScopes`) covering 3-phase input/rectifier/DC-bus/inverter/bypass/battery/output device views, end-to-end utility->UPS->ATS->busway->PDU->rack power topology NetMap management, and kWh energy / peak kW demand billing accounts and calculations.
- Add Branded PDF Statement Generation & Automated Email Delivery (traffic and power usage statements with embedded vector charts, 95th-percentile / peak kW summary, 12-period history, immutable persisted finalized PDF artifact verified by `statement_sha256` for byte-reproducible historical downloads/emails after raw telemetry expires, on-demand modal and scheduled period-close dispatch) plus HTML notification templates with inline metric sparkline/chart graphs and highlighted syslog match context.
- Ship an Observium-Parity NOC Dashboard Pack built on `@carverauto/serviceradar-dashboard-sdk` (`~/src/serviceradar-sdk-dashboard`) covering Backbone Capacity, Sensor Tiles & Arc Gauges, Fibre Access Optical Power Map (OLT/district RX thresholds), and Datacentre Power NetMap.

## Impact
- Affected specs: `traffic-and-power-accounting` (new), `dashboard-sdk`, `srql`
- Affected code:
  - `go/pkg/mapper/` and SNMP collector (`UPS-MIB`, APC/Eaton/Vertiv/PDU walkers emitting JetStream power telemetry)
  - `elixir/serviceradar_core/lib/serviceradar/accounting/` (95th-percentile calculator, billing periods, power billing, PDF statement generator, scheduled email dispatcher)
  - `elixir/serviceradar_core/lib/serviceradar/notifications/` (HTML email templates with inline chart rendering & highlighted syslog context)
  - `rust/srql/src/query/` (`billing_accounts.rs`, `billing_periods.rs`, `power_telemetry.rs`, multi-port aggregate & 95th-percentile rollups)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/` (traffic billing, power topology, power billing, and statement APIs + `NarrowScopes`) and `live/accounting_live/`, `live/power_live/`
  - `~/src/serviceradar-sdk-dashboard` / catalog packages (`noc-operations-pack`, `datacenter-power-netmap`, `fibre-optical-access-map`)
