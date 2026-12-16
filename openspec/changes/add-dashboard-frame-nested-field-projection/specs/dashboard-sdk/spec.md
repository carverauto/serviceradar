## ADDED Requirements

### Requirement: Frame fields may name nested keys
A dashboard data frame's `fields` entry SHALL be matched first as an exact top-level row key. When no top-level key matches, an entry containing `.` SHALL be resolved as a path into map-valued columns, and the host SHALL project the resolved value at the same nesting, merging paths that share a parent. A path that does not resolve SHALL be omitted without creating an empty parent. When a frame declares both a whole column and a path inside it, the delivered row SHALL carry the whole column.

#### Scenario: A frame narrows a map column to the keys it uses
- **GIVEN** a frame whose rows carry a `metadata` map with many keys
- **AND** the frame declares `fields` of `uid`, `metadata.site` and `metadata.flag`
- **WHEN** the host delivers the frame
- **THEN** each row SHALL carry `uid` and a `metadata` map containing only `site` and `flag`
- **AND** no other `metadata` key and no undeclared column SHALL be present

#### Scenario: Existing top-level fields are unchanged
- **GIVEN** a frame declaring only top-level fields, including a column whose name contains `.`
- **WHEN** the host delivers the frame
- **THEN** each row SHALL carry exactly those top-level values, as before this requirement

#### Scenario: An unresolved path is omitted
- **GIVEN** a frame declaring `metadata.missing` and `hostname.part`, where `metadata` has no `missing` key and `hostname` is a string
- **WHEN** the host delivers the frame
- **THEN** neither path SHALL appear in the row, and no empty `metadata` or `hostname` map SHALL be created

#### Scenario: Change detection ignores keys the frame did not declare
- **GIVEN** a frame declaring `metadata.site`
- **AND** consecutive evaluations return the same `site` while another `metadata` key changes
- **WHEN** the host evaluates the frame twice
- **THEN** both deliveries SHALL carry the same `content_hash`
