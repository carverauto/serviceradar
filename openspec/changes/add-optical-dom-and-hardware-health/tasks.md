## 1. CNPG Current-State Schema & JetStream Telemetry Contracts
- [ ] 1.1 Create migrations and Ash resources for `platform.device_transceivers`, `platform.device_sensors`, `platform.device_hardware_entities`, and `platform.device_hardware_resources`.
- [ ] 1.2 Define JetStream metric subjects/types for optical DOM (`transceiver.rx_power_dbm`, `transceiver.tx_power_dbm`, `transceiver.bias_ma`, `transceiver.temp_c`, `transceiver.voltage_v`), hardware sensors, and hardware resources, wired through `event_writer` to StarRocks (when enabled) or CNPG.
- [ ] 1.3 Add `uptime_seconds` / `last_reboot_at` projection on `ServiceRadar.Inventory.Device` and a backend-aware daily availability interval rollup helper reading from the active availability-history store (StarRocks when enabled, CNPG otherwise) across UTC day boundaries, carrying forward the prior state across quiet days with no transitions, classifying only uncovered pre-history or explicit `unknown` intervals as `unknown`/`no_data`, and excluding `unknown` intervals/days from the aggregate uptime percentage denominator.

## 2. Dual-Path Collection (gNMI + SNMP)
- [ ] 2.1 Extend `rust/gnmi-collector` to subscribe to and project `openconfig-platform-transceiver` (TX/RX optical power, bias, temp, voltage, thresholds, form-factor, serial, part number) and `openconfig-platform` component/sensor telemetry with zero hot-path allocations.
- [ ] 2.2 Implement SNMP walkers in `go/pkg/mapper` and SNMP collector for `ENTITY-MIB` (`entPhysicalTable`), `ENTITY-SENSOR-MIB`, Cisco/Juniper/Arista DOM & environmental MIBs, `HOST-RESOURCES-MIB` (`hrProcessorLoad`, `hrStorageTable`), and vendor TCAM/hardware resource tables.
- [ ] 2.3 Seed table-walk-capable vendor CPU, memory, and environmental templates in `builtin_templates.ex` and align with `add-device-environmental-snmp-metrics`.

## 3. HTTP API & SRQL Surface
- [ ] 3.1 Add RBAC-protected HTTP/JSON endpoints for fleet optical health triage, per-device transceivers/attenuation history, hardware sensors, entity inventory, hardware resources, and 365-day availability heatmap (registered in `NarrowScopes`).
- [ ] 3.2 Add SRQL entities `in:transceivers` (projecting and filtering directional `rx_margin_db` and `tx_margin_db`), `in:device_sensors`, `in:device_hardware_entities`, and `in:device_hardware_resources` in `rust/srql` and register them in `srql/catalog.ex`.

## 4. Operator UI Parity
- [ ] 4.1 Build the Fleet Optical Health page (`Triage`, `List`, `Fleet Map` tabs, 4 mutually exclusive `health` states `ok`/`warning`/`alert`/`no_readings`, separate independent directional `<3 dB` `rx_margin_db`/`tx_margin_db` flags and `RX low`/`RX high`/`TX low`/`TX high` filters, TX/RX dBm margin bars, 24h sparklines, and multi-month attenuation trend drilldown).
- [ ] 4.2 Add inline transceiver DOM badges and lane metrics (model, type, temp, voltage, TX/RX mW & dBm, bias mA) to the Device Ports/Interfaces table.
- [ ] 4.3 Upgrade Device Overview and Server Overview in `device_live` with uptime/last-reboot, CVE count/KEV/EPSS badges, 365-day availability heatmap (reconstructed across UTC day boundaries from the active StarRocks/CNPG reader with state carry-forward across quiet days, `unknown`/`no_data` neutral cells for uncovered history, and observed-only uptime denominator), per-module CPU/memory graphs, per-core server CPU sparkline grid, stacked memory breakdown, TCAM/resource progress bars, and Health/Inventory tabs.
- [ ] 4.4 Add unit and integration tests across Rust, Go, Elixir, and LiveView using synthetic fixtures (plus live verification against containerlab cEOS/SR Linux where applicable).
