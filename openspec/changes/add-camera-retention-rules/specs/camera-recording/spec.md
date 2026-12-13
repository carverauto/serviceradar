## ADDED Requirements

### Requirement: Retention Rules For Groups Of Cameras

An operator SHALL be able to give the cameras picked by an SRQL query their own archive retention period. A stream's own override SHALL win over every rule, the enabled rule with the lowest priority number SHALL win over other rules, and the installation's default SHALL apply when no rule picks the camera. A plan maximum SHALL cap the result.

#### Scenario: Rule for a group
- **GIVEN** a default of 14 days and a rule of 90 days for `in:cameras tags.zone:entrance`
- **WHEN** a camera tagged `zone=entrance` records
- **THEN** its archived video SHALL be kept for 90 days
- **AND** video of a camera without the tag SHALL be kept for 14 days

#### Scenario: Camera added later
- **GIVEN** the same rule
- **WHEN** a new camera with that tag starts recording
- **THEN** the rule SHALL apply to it without further action

#### Scenario: Override on one stream
- **GIVEN** a camera picked by a 90-day rule
- **WHEN** its stream has an override of 7 days
- **THEN** that stream's video SHALL be kept for 7 days

#### Scenario: Two rules pick one camera
- **GIVEN** a rule of 90 days with priority 10 and a rule of 30 days with priority 20 that both pick a camera
- **THEN** its video SHALL be kept for 90 days

#### Scenario: Recording on hold
- **WHEN** a rule makes a recording on hold older than its retention period
- **THEN** the recording SHALL NOT be deleted

### Requirement: A Rule Never Deletes Video By Accident

Before a rule is saved, deleted, disabled or reordered, the product SHALL show how much video the change will delete and SHALL require confirmation whenever the change shortens any stream's period, even if no footage expires immediately. The preview and confirmation SHALL include cameras that an edited query no longer matches. A failed query SHALL NOT change any retention period. A rule whose query has a time filter SHALL be refused. When the period the rules give a stream gets shorter for any reason other than a person's change on the settings page, the shorter period SHALL start 24 hours later and SHALL publish an event. A plan maximum SHALL be applied on top at its own effective time, with no extra wait.

#### Scenario: Shorter period
- **GIVEN** cameras with 30 days of video
- **WHEN** an operator changes their rule from 30 to 7 days
- **THEN** the page SHALL show how much video is older than 7 days and ask for confirmation before saving

#### Scenario: Rule deleted
- **GIVEN** cameras with 90 days of video kept by a 90-day rule, and a default of 14 days
- **WHEN** an operator deletes the rule
- **THEN** the page SHALL show how much video is older than 14 days and ask for confirmation before deleting the rule

#### Scenario: Query fails
- **GIVEN** a camera kept for 90 days by a rule
- **WHEN** the rule's query cannot be run
- **THEN** the camera SHALL stay at 90 days and a health check SHALL report the rule

#### Scenario: Time filter refused
- **WHEN** an operator saves a rule for `in:cameras time:last_24h`
- **THEN** the rule SHALL NOT be saved and a message SHALL say that a rule's query cannot use a time filter

#### Scenario: Tag removed
- **GIVEN** a camera kept for 90 days by a rule on its tag, and a default of 14 days
- **WHEN** the tag is removed
- **THEN** an event SHALL name the camera, both periods and the time of the change
- **AND** no video SHALL be deleted under the 14-day period for 24 hours

### Requirement: Camera Retention In SRQL

`in:cameras` SHALL return the retention period and source of that period for each recorded stream, and SHALL accept them as filters.

#### Scenario: Cameras of a rule
- **WHEN** an operator runs `in:cameras retention_rule:"Entrances"`
- **THEN** the result SHALL be the cameras with a recorded stream that takes its period from that rule

#### Scenario: Group by device fields
- **WHEN** an operator filters `in:cameras` by model or tag
- **THEN** the result SHALL be the cameras whose device matches

### Requirement: Storage Needed By Recorded Cameras

The product SHALL report how much archive space the recorded cameras need for their retention periods, including the space kept free above the overwrite threshold, and how many hours of video each recorder disk holds. It SHALL use measured rates where there is enough history and the stream's bitrate otherwise. It SHALL use the configured overwrite threshold when a space limit and an overwrite policy apply and assume 90% otherwise. For each bucket it SHALL add and separately report locked bytes once per object. These include held, quarantined or provider-blocked copies outside their streams' retention windows and verified archive receipts without a matching catalog entry, regardless of age. The figures SHALL be available in the settings, as metrics and to a control plane.

#### Scenario: Camera added
- **GIVEN** cameras that need 900 GB and an overwrite threshold of 90%
- **WHEN** a camera with a stream of 3 Mbps and 30 days of retention is set to record
- **THEN** the space needed SHALL rise by about 1,100 GB before the camera has any history

#### Scenario: Video that cannot be deleted
- **GIVEN** an overwrite threshold of 90% and cameras with 900 GB of video within their retention periods
- **WHEN** another 180 GB on hold is older than the retention periods
- **THEN** the space needed SHALL be 1,200 GB
- **AND** the 180 GB SHALL also be reported as a separate figure

#### Scenario: Verified receipt without a catalog entry
- **GIVEN** a bucket with 900 GB of video within retention and a 90% overwrite threshold
- **WHEN** verified receipts for another 180 GB in that bucket have no matching catalog entries
- **THEN** the bucket SHALL report 180 GB locked and 1,200 GB needed

#### Scenario: Unknown bitrate
- **WHEN** a recorded stream has neither history nor a known bitrate
- **THEN** it SHALL be listed as not included in the figure

#### Scenario: Kept without limit
- **WHEN** a stream is kept without limit
- **THEN** its bytes per day SHALL be reported apart from the space needed
