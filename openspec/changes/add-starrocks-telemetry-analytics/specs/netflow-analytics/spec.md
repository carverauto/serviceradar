## ADDED Requirements

### Requirement: NetFlow collection requires StarRocks
The system SHALL store NetFlow, sFlow and IPFIX flows only in StarRocks and SHALL NOT write a flow row to CNPG, whether or not StarRocks is enabled. Enabling the NetFlow collector SHALL require StarRocks analytics: the Helm chart SHALL refuse to render `flowCollector.enabled` without `analytics.starrocks.enabled`. A flow batch that reaches EventWriter while StarRocks is disabled SHALL be acknowledged without being stored or used to derive BGP observations, and EventWriter SHALL log that StarRocks is required once per node rather than once per batch.
Flow serving is warehouse-only: a flow read SHALL be answered from StarRocks when it is enabled, and SHALL otherwise be refused with an explicit warehouse-required error rather than answered from CNPG. No reader SHALL query the CNPG `ocsf_network_activity` hypertable or its continuous aggregates for flows.

#### Scenario: Flows are persisted with StarRocks enabled
- **WHEN** EventWriter persists a flow batch while StarRocks is enabled
- **THEN** the rows are Stream Loaded into the warehouse `ocsf_network_activity` table and the BGP observations derived from them are stored
- **AND** no row is written to the CNPG `platform.ocsf_network_activity` hypertable
- **AND** a failed warehouse load fails the JetStream acknowledgement instead of falling back to CNPG

#### Scenario: Collector enablement without the warehouse
- **WHEN** `flowCollector.enabled` is true and `analytics.starrocks.enabled` is false
- **THEN** chart rendering fails with an error naming `analytics.starrocks.enabled`
- **AND** no collector workload is deployed

#### Scenario: Flows arrive without the warehouse
- **WHEN** a flow batch reaches EventWriter while StarRocks is disabled
- **THEN** the batch is acknowledged and nothing is written to CNPG or derived from it
- **AND** EventWriter logs once per node that NetFlow ingestion requires StarRocks

#### Scenario: A flow read with StarRocks disabled
- **WHEN** a dashboard panel or an `in:flows` query runs while StarRocks is disabled
- **THEN** the read is refused with an explicit warehouse-required error
- **AND** no flow rows are served from the CNPG hypertable

#### Scenario: Warehouse without NetFlow
- **WHEN** `analytics.starrocks.enabled` is true and `flowCollector.enabled` is false
- **THEN** the NetFlow collector is not deployed
- **AND** other telemetry datasets may still persist to StarRocks

### Requirement: Exact accelerated flow analytics
The system SHALL preserve exact flow totals, sampling semantics, nullable ports, classification and filter semantics when using StarRocks aggregates, SHALL read an hourly aggregate only when the requested bucket, filters and aggregation re-aggregate from it exactly, and SHALL otherwise read the exact raw table.
A whole-hour bucket is answered at the hour grain. Requested windows are not hour-aligned, so the hours holding the window start and end are returned whole, including traffic just outside the request, and the warehouse alone answers it -- edges are never completed from CNPG or a second store. That grain is a property of the requested bucket, not of the source read, so a query that falls back from an aggregate to the raw table scores the same hours.

#### Scenario: Window bound falls inside an hour
- **WHEN** a bucketed flow query starts or ends part way through an hour and the requested bucket is a whole number of hours
- **THEN** the hourly rows holding the window start and end contribute in full
- **AND** the edge buckets are not completed from CNPG or a separate raw query
- **AND** the same window bounds are used whether the query reads the hourly aggregate or the raw table

#### Scenario: Window bound falls exactly on an hour
- **WHEN** a whole-hour bucketed query ends exactly on an hour
- **THEN** the bucket that starts at that hour is included, matching the hour-of-week profile route
- **AND** the aggregate and the raw table return the same trailing bucket

#### Scenario: Requested shape the aggregate cannot reproduce
- **WHEN** the bucket is shorter than an hour, or a filter, series or value field is absent from the hourly aggregate
- **THEN** the query reads the raw StarRocks table instead
- **AND** the result matches synthetic raw ground truth

#### Scenario: Classification requires omitted dimensions
- **WHEN** a source-port or source/destination CIDR rule requires fields absent from an aggregate
- **THEN** the query uses an exact eligible source rather than classifying aggregate rows incorrectly

#### Scenario: Rewrite is unavailable
- **WHEN** StarRocks cannot rewrite a dashboard query to a fresh eligible materialized view
- **THEN** an explicit proven plan or raw fallback maintains correctness
- **AND** profiling exposes the chosen source and latency for acceptance

#### Scenario: A materialized view has fallen behind its source
- **WHEN** an hourly view's newest bucket trails the newest source row inside the freshness lookback by more than the configured tolerance
- **THEN** the query is served from the StarRocks raw table instead, never from CNPG
- **AND** the fallback scores the same whole hours the view would have, so the gate cannot change a bucket's value
- **AND** a view that is level with an idle source table is still read, because freshness is the view's lag behind that source rather than its age against the wall clock
- **AND** a source with no rows inside the freshness lookback is read from the view, the same as a source table that holds no rows
- **AND** a source row inside the lookback with no view row inside it is treated as stale
- **AND** an answered probe that confirms an inactive, failed, or overdue refresh selects the StarRocks raw table

#### Scenario: A materialized view's freshness probe does not answer
- **WHEN** a freshness probe fails or returns unreadable data from a refresh or high-water probe
- **THEN** the reader reuses the last verdict for that view and its freshness thresholds for up to 15 minutes after it was reached
- **AND** the reader selects the StarRocks raw table when the verdict is missing, expired, or reuse is disabled by setting the rollup cache TTL to zero

#### Scenario: Approximation is requested
- **WHEN** an explicitly supported approximate analytical operation is selected
- **THEN** the response identifies approximation and its documented accuracy contract
- **AND** exact traffic totals are not silently replaced by sketches

### Requirement: Flow attribution and enrichment use the CNPG catalog
The system SHALL join StarRocks-served flow history to CNPG current-state attribution and enrichment through the JDBC catalog, and SHALL NOT dual-query those stores in application code.

#### Scenario: Live process correlation on historical flows
- **WHEN** an authorized caller asks for current process attribution on StarRocks-served flows
- **THEN** the query joins `serviceradar.ocsf_network_activity` to allowlisted CNPG process-correlation current-state
- **AND** traffic totals come only from the StarRocks observation
- **AND** the correlator does not write StarRocks

#### Scenario: Prefix-tag or device enrichment
- **WHEN** an authorized caller filters or groups StarRocks-served flows by current prefix tags or device identity
- **THEN** StarRocks joins the allowlisted CNPG enrichment tables
- **AND** EventWriter ingest-time tag snapshots on the observation remain unchanged
