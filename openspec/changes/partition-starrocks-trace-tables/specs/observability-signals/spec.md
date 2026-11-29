## ADDED Requirements

### Requirement: StarRocks trace detail lookups are time-bounded by the trace's fixed day
On the StarRocks backend on the partitioned trace layout, when the trace detail page is opened from the traces list and the listed row carries a `day`, the link SHALL carry that `day` and the page SHALL look up the trace summary within the window from `day` to `day` plus one day plus the summary writer's horizon, and SHALL take only the row whose `(trace_id, day)` matches the link exactly. When no row matches, or the link carries no `day`, the page MUST look the summary up by trace id without a time bound and take the newest row. The span query SHALL always carry a time bound: the window derived from the summary when one is found, otherwise the window of the link's `day` or, without one, the last day. It SHALL return the spans of the trace id within that window, the whole trace as today, under the page's existing 1,000-span cap and truncation notice; spans of every row of the trace are eligible within that cap, so for a split trace the span list can include spans counted in another row's aggregates. When the summary has expired before some of its spans, those spans open through the same bounded raw-span path. On the CNPG backend, and on the legacy StarRocks trace layout, trace detail SHALL keep its current behavior and the summary row shape is unchanged.

#### Scenario: Opening a trace from the list
- **WHEN** a user selects a trace in the traces list with StarRocks enabled
- **THEN** the trace detail page looks up the summary within the window of that row's `day` and opens the row with that exact `day`
- **AND** loads the trace's spans within the window derived from that summary

#### Scenario: Opening a link long after it was created
- **WHEN** a user opens a trace link whose trace has received later spans since the link was made
- **THEN** the summary is still found within the window of the link's `day`

#### Scenario: A split trace with a newer row in the same window
- **WHEN** a link carries `day` D and the same trace has a later-day row whose `timestamp` also lies in D's window and is newer
- **THEN** the page opens the row keyed by D

#### Scenario: Detail of a split trace shows the whole trace
- **WHEN** a link opens one row of a split trace and the span window also covers spans that belong to the trace's other row
- **THEN** the span list includes those spans, while the header shows the opened row's aggregates

#### Scenario: The linked row has expired
- **WHEN** no row of the trace has the link's `day`
- **THEN** the page falls back to the newest row by trace id

#### Scenario: Opening a shared trace link without a day
- **WHEN** a user opens a trace detail link that carries only the trace id
- **THEN** the page finds the summary by trace id without a time bound and renders the trace

#### Scenario: A trace with spans but no summary yet
- **WHEN** neither summary lookup finds the trace on StarRocks
- **THEN** the page queries its spans within a bounded window and renders them if found
- **AND** renders the not-found state otherwise

#### Scenario: CNPG trace detail is unchanged
- **WHEN** the CNPG backend serves trace detail and no summary is found
- **THEN** the span query carries no time clause, as it does today

#### Scenario: Legacy StarRocks trace detail is unchanged
- **WHEN** the StarRocks warehouse is on the legacy trace layout
- **THEN** summary rows carry no `day` and trace detail behaves as before this change
