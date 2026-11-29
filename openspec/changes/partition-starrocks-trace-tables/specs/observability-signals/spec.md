## ADDED Requirements

### Requirement: Trace detail lookups are time-bounded when the caller knows the trace's time
When the trace detail page is opened from the traces list, the link SHALL carry the listed row's timestamp and the page SHALL bound its trace summary lookup to that row's day. When the timestamp is absent, as on a shared or older link, the page MUST still load the trace through an unbounded lookup by trace id.

#### Scenario: Opening a trace from the list
- **WHEN** a user selects a trace in the traces list
- **THEN** the trace detail page looks up the summary within that row's day
- **AND** loads the trace's spans within the window derived from that summary

#### Scenario: Opening a shared trace link without a timestamp
- **WHEN** a user opens a trace detail link that carries only the trace id
- **THEN** the page finds the summary by trace id without a time bound and renders the trace
