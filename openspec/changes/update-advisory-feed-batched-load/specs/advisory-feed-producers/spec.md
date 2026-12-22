## ADDED Requirements

### Requirement: Advisory Feed Runs Commit In Bounded Batches

The advisory feed loader SHALL commit each chunk of changed advisories in its
own transaction, writing every advisory row together with its complete
coordinate, configuration, and assertion replacement, and SHALL NOT hold one
transaction across a whole feed run. For every provider a chunk SHALL hold at
most 2,000 records and at most 16 MiB of serialized records, except that a
single record larger than 16 MiB SHALL commit alone in its own chunk rather
than be split across transactions. It SHALL record the advisories a run
observes as an in-memory set of advisory ordinals rather than as one database
row per source object, and SHALL write nothing for an unchanged advisory. A
stored advisory counts as unchanged whether or not it is current, so a run
continues from what an unfinished run committed. Only
after the whole run has loaded and its completeness and distinct observed count
have validated SHALL it promote every observed advisory that is not current and withdraw the
feed's current advisories that the run did not observe, each in batches of at
most 1,000 rows that commit separately. Generation metadata SHALL be promoted only
after that.

#### Scenario: Partial failure withdraws nothing

- **GIVEN** a feed with current advisories
- **WHEN** a run fails after some of its chunks have committed
- **THEN** every previously current advisory SHALL remain current
- **AND** each advisory a committed chunk replaced SHALL carry its complete replacement and never a mix of old and new children
- **AND** no advisory first introduced by the failed run SHALL become current

#### Scenario: A run continues from an unfinished run

- **GIVEN** a feed whose last run was cut off after it committed some advisories
- **WHEN** a later run reads the same source objects
- **THEN** it SHALL write no row for the advisories that are already stored unchanged
- **AND** once it completes and validates, those advisories SHALL become current together with the ones it wrote
- **AND** the minimum size accepted for its snapshot SHALL be derived from the current advisories only

#### Scenario: Complete run withdraws only absent advisories

- **GIVEN** a feed whose current advisories include some the new snapshot omits
- **WHEN** a complete run validates
- **THEN** exactly the current advisories absent from the snapshot SHALL stop being current, in batches of at most 1,000 rows
- **AND** the withdrawn advisory rows SHALL be retained for provenance

#### Scenario: Chunks are bounded by records and bytes

- **GIVEN** a run of any provider whose changed records exceed 2,000 records or 16 MiB of serialized records
- **WHEN** the loader commits them
- **THEN** no chunk transaction SHALL hold more than 2,000 records or more than 16 MiB of serialized records
- **AND** a single record larger than 16 MiB SHALL commit alone in its own chunk, whole

#### Scenario: Steady state writes nothing

- **GIVEN** a complete run over a corpus identical to the current one
- **WHEN** it completes
- **THEN** it SHALL write no advisory, coordinate, assertion, or presence row

#### Scenario: Truncated snapshot keeps the served corpus

- **GIVEN** a run whose observed advisory count is below the expected minimum or differs from its validated snapshot count
- **WHEN** the run reaches finalization
- **THEN** it SHALL NOT promote or withdraw anything

#### Scenario: Advisories the ordinal backfill has not reached

- **GIVEN** advisory rows that predate the ordinal column and are numbered by a post-startup backfill job rather than by a migration
- **WHEN** a complete run validates before that job has numbered them
- **THEN** each such advisory the run observes SHALL be numbered and stay current
- **AND** each such current advisory the run did not observe SHALL be withdrawn

### Requirement: Assertion History Records Replaced Content

The system SHALL copy a package assertion into
`advisory_package_assertion_history` when its content is replaced or the
assertion is removed from its advisory, and SHALL NOT add a history row when an
unchanged assertion is written again. The feed generation, the row timestamps
and the digest of the downloaded archive are not content for this comparison.
History SHALL NOT be an input to endpoint matching.

#### Scenario: An unchanged assertion is written again

- **GIVEN** an advisory changed and its statement about one package did not
- **WHEN** a later run writes the advisory and all its assertions again
- **THEN** the unchanged assertion SHALL add no history row

#### Scenario: An assertion is replaced and then removed

- **GIVEN** a stored assertion that a package is not affected
- **WHEN** a later run stores that the package is affected, and another run removes the assertion
- **THEN** the history SHALL hold the not-affected version and then the affected version, each with the generation that last wrote it
