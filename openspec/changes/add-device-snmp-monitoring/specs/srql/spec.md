## ADDED Requirements

### Requirement: Query scalar and indexed SNMP readings
SRQL SHALL expose authorized current readings through `in:snmp_facts` and numeric history through `in:snmp_metrics` with canonical device, instance and base OID, full row index, observation time, name, type, source profile and available units.

#### Scenario: Distinct tables and composite indexes
- **GIVEN** two different columns share a row suffix and one table has indexes 4.2 and 4.20
- **WHEN** a client filters by device, base OID and full row index 4.2
- **THEN** the matching series excludes the other table, other row, scalars and other devices
- **AND** the result requires no interface ID and existing interface filters remain compatible

#### Scenario: Text and numeric readings
- **WHEN** a device reports a text label, a counter and a decreasing capacity level
- **THEN** facts retain the latest value and timestamp for each instance without creating numeric history for the label
- **AND** the capacity remains a gauge, counters retain reset semantics and scaling is applied once
- **AND** an older replay cannot replace a newer fact

#### Scenario: Backend and permissions
- **WHEN** an authorized client requests numeric history on a deployment with or without StarRocks
- **THEN** history comes from the configured telemetry backend alone with equivalent filtering and pagination
- **AND** latest facts remain available from the current-state store
- **AND** device scope applies equally to both results and inaccessible devices disclose no facts or series
