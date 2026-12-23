## ADDED Requirements

### Requirement: Recording Rules
An operator SHALL be able to define an ordered list of rules that each pick cameras with an SRQL query and set whether they are recorded, which stream, where it is stored, whether it is indexed for visual search and, optionally, how long its archived video is kept.
A camera's own recording settings SHALL win over every rule. Otherwise the first enabled rule that picks the camera SHALL decide all of these, and a camera that no rule picks SHALL NOT be recorded. No rule SHALL exist until an operator creates one.

#### Scenario: New camera
- **GIVEN** a rule that records `in:cameras vendor:axis`
- **WHEN** discovery adds a camera of that vendor and a recorder has a free session
- **THEN** the camera SHALL start recording without further action
- **AND** its settings SHALL show the rule they come from

#### Scenario: Two rules pick one camera
- **GIVEN** a first rule that does not record `in:cameras tags.zone:private` and a second rule that records `in:cameras`
- **WHEN** a camera is tagged `zone=private`
- **THEN** it SHALL NOT be recorded because of the second rule

#### Scenario: Camera with its own settings
- **GIVEN** a camera with a recording policy made by hand before rules existed
- **WHEN** a rule that picks the camera is saved
- **THEN** whether and how the camera is recorded SHALL NOT change
- **AND** the page SHALL show that it uses its own settings

#### Scenario: Return to the rules
- **WHEN** an operator chooses to use rules instead of a camera's own settings
- **THEN** the page SHALL show what changes for the camera before applying it

#### Scenario: No rules
- **WHEN** an installation has no rules
- **THEN** the settings page SHALL offer to prepare a rule that records all cameras
- **AND** nothing SHALL be recorded before the operator has seen its preview and saved it

### Requirement: Stream Choice Across Vendors
A recording rule SHALL choose one stream per camera as the highest, the lowest or a named stream, comparing streams by reported picture size and then bitrate.
A chosen stream SHALL be kept while the camera offers it and the rule's choice is unchanged. A camera without a stream of that name, or whose several streams cannot be compared, SHALL be listed with that reason and SHALL NOT have another stream recorded in its place.

#### Scenario: Highest stream of different vendors
- **GIVEN** one camera with streams "High" and "Low" and another with "quality" and "mobile", all with a reported picture size
- **WHEN** a rule records the highest stream of both
- **THEN** the stream with the largest picture SHALL be recorded for each

#### Scenario: Name not found
- **WHEN** a rule records the stream "Medium" and a camera has none with that name
- **THEN** the camera SHALL be listed as waiting because no stream has that name

### Requirement: Automatic Recorder Assignment
The system SHALL assign each camera that a rule records to the recorder with the most free sessions, using the session limit each recorder reports, and SHALL list every camera it cannot assign with the reason.
A camera SHALL NOT be moved from its recorder without an operator's action, and a recording camera SHALL NOT lose its session to a camera of an earlier rule. Waiting cameras SHALL be tried again on every pass.

#### Scenario: More cameras than sessions
- **GIVEN** two recorders without cameras that accept 16 sessions each
- **WHEN** a rule that picks 300 cameras is saved
- **THEN** 16 cameras SHALL be assigned to each recorder
- **AND** 268 cameras SHALL be listed as waiting because all recorder sessions are used
- **AND** a health check SHALL report them

#### Scenario: Recorder added
- **GIVEN** cameras that wait for a session
- **WHEN** another recorder becomes available
- **THEN** waiting cameras SHALL be assigned to it and no assigned camera SHALL move

#### Scenario: Plan limit
- **WHEN** a rule picks more cameras than the plan allows to record
- **THEN** the remaining cameras SHALL be listed as waiting with "limited by your plan"

#### Scenario: Recorder does not answer
- **WHEN** a recorder with assigned cameras stops answering
- **THEN** its cameras SHALL stay assigned to it and be reported
- **AND** it SHALL NOT get further cameras

### Requirement: Rules Are Applied From A Stored Result
The system SHALL store the result of the rules for each camera, SHALL work it out again at least every five minutes, after every change to a rule and before archive deletion selects recordings, and recording and deletion SHALL use only the stored result.
If a rule's query fails, cameras picked by a rule before it SHALL be handled, every other camera SHALL keep its stored result, cameras without one SHALL stay undecided, and a health check SHALL name the rule.

#### Scenario: Query fails
- **GIVEN** a camera recorded and kept for 90 days by a rule
- **WHEN** the rule's query cannot be run
- **THEN** the camera SHALL keep recording and stay at 90 days, and a health check SHALL report the rule

#### Scenario: New camera while a query fails
- **GIVEN** a first rule that excludes private areas and whose query fails, and a second rule that records all cameras
- **WHEN** a new camera is discovered
- **THEN** it SHALL NOT start recording until the first rule's query works again

#### Scenario: Camera is missing
- **WHEN** a camera stops being reported by its vendor system but is not removed
- **THEN** it SHALL keep its settings and its recorder

#### Scenario: Camera is removed
- **WHEN** a camera is removed
- **THEN** its recording SHALL stop, its session SHALL become free and its video SHALL keep its retention

### Requirement: Unattended Changes Do Not Stop Recording At Once
When the result for a recorded camera changes for any reason other than a change an operator confirmed, the system SHALL wait 24 hours before it stops recording, changes how the camera is recorded or shortens its retention, and SHALL publish an event that names the rule, the cameras, the old and new settings and the time.
If the old result returns within that time the change SHALL be dropped. Starting to record and longer retention SHALL apply at once. A recorded stream that the camera no longer offers SHALL be replaced at once. A plan maximum SHALL apply at its own effective time.

#### Scenario: Camera briefly leaves a query
- **GIVEN** a camera recorded by a rule on its tag
- **WHEN** the tag is removed and restored one hour later
- **THEN** recording SHALL continue without interruption and no video SHALL be deleted

#### Scenario: Tag removed
- **GIVEN** a camera recorded by a rule on its tag and picked by no other rule
- **WHEN** the tag is removed
- **THEN** an event SHALL name the camera and the time recording will stop
- **AND** recording SHALL stop 24 hours later if the tag is not restored

#### Scenario: Shorter retention
- **GIVEN** a camera kept for 90 days by a rule on its tag and then picked by a rule of 14 days
- **WHEN** the tag is removed
- **THEN** no video SHALL be deleted under the 14-day period for 24 hours

#### Scenario: Keep as it is
- **WHEN** an operator chooses to keep the settings of a camera with a waiting change
- **THEN** they SHALL become the camera's own settings and the change SHALL be dropped

### Requirement: Retention From Recording Rules
A recording rule SHALL be able to set the archive retention of the cameras it picks. A stream's own override SHALL win over the rule, and the installation's default SHALL apply when the first rule that picks the camera sets none or no rule picks it.
A camera with its own recording settings SHALL still take its retention from the rule when its stream has no override. A plan maximum SHALL cap the result. A stream that stops being recorded SHALL keep the retention it had until an operator changes it. A recording on hold SHALL NOT be deleted.

#### Scenario: Rule for a group
- **GIVEN** a default of 14 days, a first rule that records `in:cameras tags.zone:entrance` for 90 days and a second rule that records all cameras without a retention
- **THEN** archived video of a camera tagged `zone=entrance` SHALL be kept for 90 days
- **AND** video of the other cameras SHALL be kept for 14 days

#### Scenario: Override on one stream
- **GIVEN** a camera picked by a 90-day rule
- **WHEN** its stream has an override of 7 days
- **THEN** that stream's video SHALL be kept for 7 days

#### Scenario: Recording turned off
- **GIVEN** a camera with 90 days of video under a 90-day rule and a default of 14 days
- **WHEN** a rule placed first turns its recording off
- **THEN** its existing video SHALL still be kept for 90 days

#### Scenario: Recording on hold
- **WHEN** a rule makes a recording on hold older than its retention
- **THEN** the recording SHALL NOT be deleted

### Requirement: Rule Preview And Confirmation
Before a rule is saved, enabled, disabled, moved or deleted, the system SHALL show the cameras it picks, the cameras that start, stop, change or wait, the added bitrate and archive space against the space limit, the sessions used and free on each recorder, and how much video will be deleted.
The system SHALL require confirmation if any camera stops recording or any stream gets a shorter retention, even if no video is due yet. The confirmation SHALL apply only to the changes shown; if they differ when saving, the new preview SHALL be shown instead. Streams with an unknown bitrate SHALL be counted and named. A lack of sessions or space SHALL be shown and SHALL NOT prevent saving.

#### Scenario: Rule that needs more recorders
- **GIVEN** 32 free sessions on recorders that accept 16 each
- **WHEN** an operator previews a rule that would start 300 cameras
- **THEN** the preview SHALL show that 32 start and 268 wait, and that 17 more recorders of that size are needed

#### Scenario: Rule deleted
- **GIVEN** a rule that records 40 cameras no other rule picks
- **WHEN** an operator deletes it
- **THEN** the page SHALL show that 40 cameras stop recording and ask for confirmation

#### Scenario: Shorter retention
- **GIVEN** cameras with 30 days of video
- **WHEN** an operator changes their rule from 30 to 7 days
- **THEN** the page SHALL show how much video is older than 7 days and ask for confirmation

#### Scenario: Cameras change before saving
- **WHEN** a camera that would stop recording is added to the difference after the preview was shown
- **THEN** saving SHALL show the new preview and SHALL NOT apply the rule

### Requirement: Fields Allowed In Rule Queries
A recording rule's query SHALL target `in:cameras` and filter only on a camera's identity, name, vendor, sensor kind, agent, gateway and device, and on the device's model, region, group and tags.
Any other field or a time filter SHALL be refused with a message that names it, including availability, lifecycle, and the recording and retention fields that rules set.

#### Scenario: Time filter
- **WHEN** an operator saves a rule for `in:cameras time:last_24h`
- **THEN** it SHALL be refused with a message that a rule's query cannot use a time filter

#### Scenario: Availability
- **WHEN** an operator saves a rule for `in:cameras availability_status:available`
- **THEN** it SHALL be refused, because recording would stop when a camera goes offline

#### Scenario: Leaving radars out
- **WHEN** an operator saves a rule for `in:cameras !sensor_kind:radar`
- **THEN** it SHALL pick every camera, including one whose plugin reported no kind, and no radar

#### Scenario: Large selection
- **WHEN** a rule's query picks 8,000 cameras
- **THEN** all of them SHALL be handled, or the query SHALL count as failed

### Requirement: Recording And Retention In Camera Queries
`in:cameras` SHALL return and filter by whether a camera is recorded, waiting or off, where that comes from and the rule's name, and by the retention period of each recorded stream and its source.

#### Scenario: Cameras that wait
- **WHEN** an operator runs `in:cameras recording_state:waiting`
- **THEN** the result SHALL be the cameras that a rule records but that could not be assigned

#### Scenario: Cameras of a rule
- **WHEN** an operator runs `in:cameras retention_rule:"Entrances"`
- **THEN** the result SHALL be the cameras with a recorded stream that takes its retention from that rule

### Requirement: Recording Rule Access And Interfaces
The system SHALL require permission to manage recording settings and to view all cameras for creating, changing or previewing a rule, and permission to view recording settings for reading rules.
Rules SHALL be available through the admin API with the same preview and confirmation as in the settings, SHALL keep a change history, and rules and cameras' own settings SHALL be part of the settings backup. Recording that starts, stops or changes because of a rule SHALL name the rule in the change history.

#### Scenario: Operator who sees only some cameras
- **GIVEN** a user who may manage recording settings but view only one group's cameras
- **WHEN** they try to save a rule
- **THEN** it SHALL be refused with a message that a rule applies to all cameras

#### Scenario: API request that needs confirmation
- **WHEN** an API client deletes a rule that records cameras without sending a confirmation
- **THEN** the request SHALL be refused and the answer SHALL contain the preview and what to send to confirm it

### Requirement: Plain Wording For Recording Settings
The recording settings and the camera recording page SHALL describe states and settings in terms an operator knows, and SHALL NOT show names of database tables, code modules or browser events, internal state or setting names, or codes from planning documents.

#### Scenario: Settings page
- **WHEN** an operator opens any tab of the recording settings
- **THEN** no text SHALL contain a table name, a module name or a code such as "C1a"

#### Scenario: Camera that is not recorded
- **WHEN** a user with permission to manage recording opens the recordings of a camera that is not recorded
- **THEN** the page SHALL say that the camera is not being recorded and why
- **AND** it SHALL offer to create a rule or to record only this camera

#### Scenario: Camera that waits
- **WHEN** a user opens the recordings of a camera that waits for a recorder
- **THEN** the page SHALL say that the camera is waiting and give the reason
