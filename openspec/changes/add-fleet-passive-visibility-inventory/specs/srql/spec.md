## ADDED Requirements

### Requirement: SRQL Passive Visibility Predicates on Devices
The SRQL translator (`rust/srql`) and `ServiceRadarWebNGWeb.SRQL.Catalog` SHALL support first-class passive visibility filter predicates on `in:devices`: `dpi_protocol:`, `ja4:`, `hassh:`, `passive_os:`, `classification_source:`, and `unclassified:` (plus read-if-present `ja4s:`).
All value filters MUST use parameterized SQL binds and stay in lockstep between `filters.rs` and `filters/params.rs`.

#### Scenario: Filter devices by single or multiple DPI protocols including dotted names
- **WHEN** a user runs `in:devices dpi_protocol:tls` or `in:devices dpi_protocol:(modbus_tcp,gnmi.candidate)`
- **THEN** SRQL translates the predicate to a bound JSONB key-existence check against `metadata -> 'dpi'` matching any requested lowercase protocol key
- **AND** negation (`!=` / `NOT IN`) returns devices without those keys, including devices with missing `metadata.dpi`

#### Scenario: Filter devices by JA4 or HASSH fingerprint
- **WHEN** a user runs `in:devices ja4:t13d0000h2_000000000001_000000000002` or `in:devices hassh:0123456789abcdef0123456789abcdef`
- **THEN** SRQL matches the corresponding normalized passive fingerprint metadata field using parameterized binds
- **AND** wildcard patterns (`ja4:%` / `hassh:%`) match devices with any non-empty fingerprint value

#### Scenario: Filter devices by passive OS family or name
- **WHEN** a user runs `in:devices passive_os:Linux` or `in:devices passive_os:%Embedded%`
- **THEN** SRQL matches passive OS family or name across `os.passive_fingerprint` and `metadata.passive_fingerprint` using parameterized binds

#### Scenario: Filter devices by classification source and unclassified status
- **WHEN** a user runs `in:devices classification_source:passive` or `in:devices unclassified:true`
- **THEN** `classification_source:passive` filters `metadata ->> 'classification_source'`
- **AND** `unclassified:true` returns devices where `type_id` is NULL or 0, or `type` is NULL, blank, or `Unknown`
- **AND** `unclassified:false` returns the exact NULL-safe complement

### Requirement: SRQL Passive Visibility Stats Grouping and Catalog Hints
The SRQL translator SHALL support `stats:` grouping on `classification_source`, `passive_os_family`, `ja4`, `hassh`, and `confidence_tier` for `in:devices`, and `ServiceRadarWebNGWeb.SRQL.Catalog` MUST expose static `known_values` and autocomplete metadata for the passive visibility predicates without executing per-keystroke database queries.

#### Scenario: Grouped stats count devices by classification source or confidence tier
- **WHEN** a user runs `in:devices stats:count() as count by classification_source` or `by confidence_tier`
- **THEN** SRQL returns grouped counts with missing values bucketed under `Unknown`

#### Scenario: Catalog advertises passive visibility completions statically
- **WHEN** the SRQL editor requests catalog metadata for `devices`
- **THEN** `dpi_protocol`, `ja4`, `hassh`, `passive_os`, `classification_source`, and `unclassified` appear in `filter_fields` with static completion hints and zero `SELECT DISTINCT` queries
