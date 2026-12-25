## ADDED Requirements

### Requirement: Select polling OIDs from the MIB library
The SNMP target and OID template editors SHALL let an operator choose objects from the MIB library. They SHALL fill the OID, name, data type, retrieval mode and delta setting from the chosen object: GET with instance 0 for a scalar, walk for a table column, and delta for a counter.

#### Scenario: Add a table counter by name
- **WHEN** an operator picks `ifHCInOctets` in the target editor
- **THEN** its OID, name and counter type are filled in, the mode is walk and delta is on

#### Scenario: Add a scalar by name
- **WHEN** an operator picks `sysUpTime`
- **THEN** the OID ends in `.0` and the mode is GET

#### Scenario: Object cannot be polled
- **WHEN** an operator picks an object that is not accessible
- **THEN** the editor explains why and does not add it
