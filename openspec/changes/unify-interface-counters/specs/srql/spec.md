## ADDED Requirements

### Requirement: Source-independent exact interface rates
The typed interface-rate query SHALL resolve all requested device/index pairs in
one read of the active telemetry backend, returning two directional octet rows,
two directional total packet rows and six packet class rows per pair. The same
selection rules SHALL apply on both backends.

#### Scenario: Sources overlap
- **WHEN** an interface has fresh usable host and SNMP octet intervals
- **THEN** select high-capacity SNMP before host before legacy SNMP
- **AND** never compute an interval across series or sum overlapping sources
- **AND** ambiguous top-ranked producers remain ambiguous

#### Scenario: Total and classified packets coexist
- **WHEN** a measured packet total and classified counts exist for one direction
- **THEN** the total supplies that direction without adding the classes
- **AND** a missing total preserves partial or complete class coverage
- **AND** measured zero, stale, reset and ambiguous rates remain distinct

#### Scenario: Unindexed or unrelated series
- **WHEN** an unbound counter or an unrelated metric with a similar name is stored
- **THEN** it cannot supply a rate for any requested pair
