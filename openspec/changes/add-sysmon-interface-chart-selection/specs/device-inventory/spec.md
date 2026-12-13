## ADDED Requirements
### Requirement: Sysmon Interface Chart Selection
The system SHALL store the Sysmon chart selection for an interface separately from its SNMP metric selection. The selection SHALL accept only the received and sent byte and packet counters reported by Sysmon.

#### Scenario: Selection is unset
- **GIVEN** interface settings with no Sysmon selection
- **WHEN** the interface shows Sysmon charts
- **THEN** it inherits the stored enabled flag and the byte counters that match the stored selection

#### Scenario: Charts are explicitly off
- **GIVEN** interface settings with an empty Sysmon selection
- **WHEN** the interface shows Sysmon charts after a reload
- **THEN** no counter is selected
- **AND** the stored SNMP selection does not re-enable them

#### Scenario: Agent chart edit on a polled interface
- **GIVEN** an interface with an SNMP selection, an enabled threshold and a polling target
- **WHEN** an operator changes or hides its Sysmon charts
- **THEN** the SNMP selection, enabled flag, thresholds, rules and polling target are unchanged
- **AND** only chart groups owned by Sysmon are cleared when the charts are hidden
