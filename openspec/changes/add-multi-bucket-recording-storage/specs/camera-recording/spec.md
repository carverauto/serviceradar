## ADDED Requirements

### Requirement: Recording storage spans several buckets
Destinations delivered by a control plane under the same provisioning reference SHALL count as one recording storage. The space limit, overwriting of the oldest video, upload holds, forecasts, warnings and usage reports SHALL add up all of its buckets. Destinations registered by an operator SHALL keep counting per endpoint and bucket.

#### Scenario: Limit covers both buckets
- **GIVEN** a limit of 1,000 GB, 700 GB of video in an earlier bucket and 250 GB in the active one, all under one control-plane reference
- **WHEN** storage use is checked
- **THEN** use SHALL be 950 GB
- **AND** overwriting SHALL start, because 90% of the limit is reached

#### Scenario: Oldest video is in the earlier bucket
- **GIVEN** video in two buckets of one storage and the policy to overwrite the oldest
- **WHEN** space has to be freed
- **THEN** the oldest unheld video SHALL be deleted first, whichever bucket holds it

#### Scenario: Operator moves to another bucket
- **GIVEN** an operator registered a second bucket under the same destination name and made it active
- **WHEN** storage use is checked
- **THEN** only the active bucket SHALL count toward the limit
- **AND** no video in the earlier bucket SHALL be overwritten to free space

### Requirement: Recordings are found across buckets
The recording catalog SHALL record, for every archived recording, the destination that holds it, and playback, download, holds and deletion SHALL use that destination and not the active one.

#### Scenario: Timeline crosses a change of bucket
- **GIVEN** a camera whose video was written to one bucket until 12:00 and to another after that
- **WHEN** a viewer plays 11:50 to 12:10
- **THEN** playback SHALL continue across 12:00 without an action by the viewer

#### Scenario: Upload waiting during a change of bucket
- **GIVEN** a recording assigned to a bucket and not uploaded yet
- **WHEN** another bucket becomes active
- **THEN** the recording SHALL be uploaded to the bucket it was assigned to

### Requirement: Control plane activates recording storage
On a hosted install the system SHALL let the authenticated control plane make a delivered destination active. It SHALL refuse while a key or an enabled recordings storage plan is missing, for an operator's destination, and while an operator's destination or one of another storage is active, and a refusal SHALL change nothing. Activation SHALL turn cloud upload on only when no destination was active before.

#### Scenario: First activation
- **GIVEN** a registered control-plane destination, its upload, playback and deletion keys and an applied storage plan with recordings enabled
- **WHEN** the control plane activates it
- **THEN** it SHALL be the active destination and cloud upload SHALL be on

#### Scenario: Upload turned off by the customer
- **GIVEN** an active control-plane destination and cloud upload turned off in the settings
- **WHEN** the control plane activates the same or another destination of that storage
- **THEN** cloud upload SHALL stay off

#### Scenario: Deletion key missing
- **GIVEN** a registered destination without a deletion key
- **WHEN** the control plane activates it
- **THEN** the request SHALL be refused with the reason and the settings SHALL be unchanged

#### Scenario: Operator uses their own bucket
- **GIVEN** an operator's own destination is active
- **WHEN** the control plane activates its destination
- **THEN** the request SHALL be refused and the operator's destination SHALL stay active

### Requirement: Storage checks stay fast at scale
Checking storage use, opening the recording settings or health page, reading metrics and building the daily usage report SHALL NOT read every archived recording. The kept totals SHALL change in the same transaction as the recordings they count, and a daily recount SHALL report any difference.

#### Scenario: Large install
- **GIVEN** 50 million archived recordings
- **WHEN** an upload checks whether there is space
- **THEN** the check SHALL use the kept totals and SHALL finish within one second

#### Scenario: Much footage on hold in nearly full storage
- **GIVEN** storage between its high-water mark and its limit
- **WHEN** uploads check whether footage that cannot be overwritten fills the space
- **THEN** they SHALL look that footage up at most once a minute on each node
- **AND** the limit itself SHALL be checked against the current total for every upload

#### Scenario: Totals differ
- **WHEN** the daily recount finds a difference
- **THEN** the totals SHALL be corrected and the difference SHALL be logged and reported as an event
