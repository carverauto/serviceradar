## ADDED Requirements

### Requirement: Disable SNMP collection from interface details

On the [interface details screen](../../../../specs/build-web-ui/spec.md#requirement-interface-details-screen),
deselecting the last SNMP metric SHALL disable collection for that interface.

#### Scenario: Disable metrics collection from details
- **GIVEN** an editor viewing an SNMP interface with collection enabled
- **WHEN** the editor deselects the last selected metric
- **THEN** metrics collection is disabled for this interface
- **AND** the page shows collection as disabled
- **AND** any related metrics charts and indicators update to the disabled state

---

## MODIFIED Requirements

### Requirement: Favorited Interface Metrics Visualization

The device details view SHALL display metrics visualizations for favorited interfaces with metrics collection enabled, positioned above the interfaces table.

#### Scenario: Display metrics for favorited interfaces
- **GIVEN** a device with interfaces that are favorited AND have metrics collection enabled
- **WHEN** the device details page loads the Interfaces tab
- **THEN** a metrics visualization section appears above the interfaces table
- **AND** displays graphs for each favorited interface's metrics

#### Scenario: Auto-select visualization type
- **GIVEN** a favorited interface with counter-type metrics (e.g., bytes in/out)
- **WHEN** the visualization renders
- **THEN** a line or area chart is displayed showing the metric over time

#### Scenario: Gauge metric visualization
- **GIVEN** a favorited interface with gauge-type metrics (e.g., utilization percentage)
- **WHEN** the visualization renders
- **THEN** a gauge or percentage chart is displayed

#### Scenario: Favorited interface metrics disabled
- **GIVEN** a device with a favorited interface that has metrics collection disabled
- **WHEN** the device details page loads the Interfaces tab
- **THEN** the metrics visualization section SHALL omit that interface's charts

#### Scenario: No favorited interfaces
- **GIVEN** a device with no favorited interfaces with metrics enabled
- **WHEN** the device details page loads the Interfaces tab
- **THEN** the metrics visualization section is not displayed
- **OR** shows an empty state message
