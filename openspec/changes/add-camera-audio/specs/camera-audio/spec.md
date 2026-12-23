## ADDED Requirements

### Requirement: Camera sound hardware is reported per camera
The system SHALL store, for each camera source, whether its discovering plugin reports a microphone and a speaker, and SHALL offer listening only where a microphone is known and talking only where a speaker is reported.
A missing or malformed report SHALL leave the stored value unchanged. An administrator MAY state that a camera without a report has a microphone.

#### Scenario: Camera without a speaker
- **GIVEN** a camera reported with a microphone and no speaker
- **WHEN** an operator with both sound permissions opens it with sound switched on
- **THEN** the speaker button is shown
- **AND** no talk button is shown

#### Scenario: Plugin that predates sound
- **WHEN** a plugin's descriptor has no sound report
- **THEN** the camera is ingested as before
- **AND** its stored sound capability does not change

### Requirement: Camera sound is off until switched on
The system SHALL keep listening, talking and sound recording off for every camera until a user with permission to manage camera recording switches each of them on, and SHALL store these switches as product settings in the database.
Recording video SHALL NOT switch on recording sound.

#### Scenario: New camera
- **WHEN** a camera with a microphone is discovered
- **THEN** the agent is not asked for its sound
- **AND** no user can listen to it

#### Scenario: Listening switched off during use
- **GIVEN** an operator listening to a camera
- **WHEN** an administrator switches listening off
- **THEN** the operator's sound stops at once
- **AND** the picture continues after at most the short interruption of reopening the relay

### Requirement: Sound never harms video
The system SHALL carry a camera's sound as a separate track that cannot interrupt, delay or alter the relay, playback or recording of its video, except for the short gap while the relay reopens after an administrator changes one of that camera's sound switches.
The page with the switches SHALL say that changing one briefly interrupts live video and recording. Listening, talking and sound failures SHALL NOT reopen the relay.
Core SHALL request sound only from agents that advertise support for it.

#### Scenario: Recorder on a camera with sound
- **GIVEN** a camera that is being recorded
- **WHEN** its relay carries sound
- **THEN** the video recording has no gap or error caused by the sound chunks

#### Scenario: Administrator changes a sound switch
- **GIVEN** a camera that is being recorded
- **WHEN** an administrator changes one of its sound switches
- **THEN** the relay may reopen once, leaving a short gap in live video and the recording
- **AND** the page has said so before the change

#### Scenario: Listeners come and go
- **GIVEN** a recorded camera with listening on
- **WHEN** users start and stop listening or talking
- **THEN** its relay is not reopened
- **AND** its video recording has no gap caused by them

#### Scenario: Unsupported sound format
- **WHEN** a camera offers only a sound format the agent does not support
- **THEN** the relay runs with video only
- **AND** the player states that the sound format is not supported

#### Scenario: Older agent
- **GIVEN** an agent that does not advertise sound support
- **WHEN** a relay is opened for a camera with listening on
- **THEN** the relay runs with video only
- **AND** the player says the agent must be upgraded for sound

### Requirement: Live listening in the browser
The system SHALL play a camera's live sound, in step with its picture, only after the viewer asks for it, and SHALL allow at most one unmuted camera on a page.
Sound SHALL be sent only to viewer sessions created for listening.

#### Scenario: Unmute a second tile
- **GIVEN** a wall where one tile is unmuted
- **WHEN** the operator unmutes another tile
- **THEN** the first tile is muted

#### Scenario: Muted viewer
- **WHEN** a viewer watches a camera without unmuting it
- **THEN** no sound data is sent to that browser

#### Scenario: Keyframe pacing
- **WHEN** the packets of a large keyframe are spread over time
- **THEN** sound packets are sent without waiting for them

#### Scenario: Websocket fallback
- **GIVEN** a viewer on the websocket fallback
- **WHEN** they look for sound
- **THEN** the player says that sound needs WebRTC

### Requirement: Separate permissions to listen and to talk
The system SHALL require `devices.cameras.audio.listen` to hear a camera and `devices.cameras.audio.talk` to speak through it, each in addition to live access to that camera and each grantable for a device group. By default only administrators SHALL hold them.
The system SHALL check the permission on every open and every press to talk, and SHALL end a listening session within 60 seconds after access is withdrawn.
While an operator talks, the system SHALL re-check the talk permission, live access to the camera and the camera's talk switch with every hold confirmation, and SHALL stop sending speech within 1 second after any of them is withdrawn.

#### Scenario: Viewer without listen permission
- **GIVEN** a user who may view a camera but not listen to it
- **WHEN** they request a viewer session with sound
- **THEN** the request is refused
- **AND** they can still watch the camera

#### Scenario: Talk granted for one device group
- **GIVEN** a user granted live viewing and talk on the device group "Entrances"
- **WHEN** they open a camera outside that group and its descendants
- **THEN** they cannot talk through it

#### Scenario: Talk permission revoked during a press
- **GIVEN** an operator is talking through a camera
- **WHEN** their talk permission or their live access to that camera is withdrawn
- **THEN** no further speech is sent to the camera after 1 second
- **AND** the talk session closes

#### Scenario: Talk switched off during a press
- **GIVEN** an operator is talking through a camera
- **WHEN** an administrator switches talk off for that camera
- **THEN** no further speech is sent to the camera after 1 second
- **AND** the talk session closes

### Requirement: Push to talk with one talker per camera
The system SHALL let one operator at a time speak through a camera, only while they hold the talk control, and SHALL show the talker's name to other users who may talk through that camera.
A press SHALL end after 60 seconds at most. The camera SHALL be released 15 seconds after the last press.

#### Scenario: Camera already in use
- **GIVEN** one operator holds the talk session of a camera
- **WHEN** a second operator presses talk
- **THEN** the second operator is refused
- **AND** sees the name of the first

#### Scenario: Browser goes away while talking
- **GIVEN** an operator is talking
- **WHEN** their tab closes, freezes or loses its connection
- **THEN** no further speech is sent to the camera after 1 second
- **AND** the camera is released for others

#### Scenario: Camera sound while talking
- **WHEN** an operator holds the talk control
- **THEN** that browser silences the camera's sound until shortly after release

#### Scenario: Camera in use in the vendor's application
- **WHEN** the camera refuses because another system is talking through it
- **THEN** the operator is told that the camera is in use elsewhere

### Requirement: Speech reaches the camera without exposing credentials
The system SHALL send an operator's speech from the browser through core, the gateway and the agent to the camera, and SHALL NOT place a camera address or credential in any browser message, talk frame, audit row or log.
The agent SHALL use the discovering assignment's stored credential and SHALL send speech only to an address that assignment may reach.

#### Scenario: Agent without talk support
- **GIVEN** an agent that does not advertise talk support
- **WHEN** an operator presses talk
- **THEN** no talk frame is sent to it
- **AND** the operator is told the agent must be upgraded

#### Scenario: Unexpected destination
- **WHEN** a controller returns a talk address outside the networks allowed to the assignment
- **THEN** the agent sends nothing to it
- **AND** the talk request fails

### Requirement: Browser microphone access is limited to ServiceRadar pages
The system SHALL allow only its own origin to request the microphone, and SHALL request it only when a user presses talk.
Access to the user's camera and screen SHALL stay denied.

#### Scenario: First press
- **WHEN** a user presses talk for the first time
- **THEN** the browser asks for microphone permission
- **AND** no page asks for it before that

#### Scenario: Page not served over HTTPS
- **WHEN** the page is not a secure context
- **THEN** the talk control is disabled and gives that reason

### Requirement: Audit of listening and talking
The system SHALL record in an append-only audit who listened to and who talked through which camera and when, each refusal, and each change to a camera's sound switches, and SHALL NOT store any sound or transcript in it.
The system SHALL write the record before sound flows and SHALL refuse the request if it cannot.
Reading the audit SHALL require `settings.audit.view`; permission to listen, talk or manage recording SHALL NOT grant it.
The system SHALL refuse every change to an audit record and every deletion of a record younger than 90 days, and SHALL delete records older than 90 days.

#### Scenario: Talk is recorded
- **WHEN** an operator talks through a camera and releases it
- **THEN** the audit shows the operator, the camera, the start and end of each press and why it ended

#### Scenario: Reader without audit permission
- **GIVEN** a user who may listen to and talk through a camera but lacks `settings.audit.view`
- **WHEN** they request its sound audit
- **THEN** no audit record is returned

#### Scenario: Audit unavailable
- **WHEN** the audit record cannot be written
- **THEN** listening or talking does not start

#### Scenario: Audit retention
- **GIVEN** one audit record 91 days old and one 89 days old
- **WHEN** the daily prune runs
- **THEN** the older record is deleted and the newer one remains
- **AND** an attempt to change or delete the newer record is refused

### Requirement: Recorded sound is separate from recorded video
The system SHALL store recorded sound separately from recorded video, SHALL keep and delete it with the video it belongs to, and SHALL serve it only to users who may both view recordings and listen to that camera.
A failure to record sound SHALL NOT stop video recording.

#### Scenario: Playback without listen permission
- **GIVEN** a recording with sound
- **WHEN** a user who may view recordings but not listen plays it
- **THEN** the video plays
- **AND** no sound is offered or served

#### Scenario: Export
- **WHEN** a user who may listen exports a recording without choosing to include sound
- **THEN** the export contains no sound

#### Scenario: Sound recording fails
- **WHEN** sound can no longer be written for a camera
- **THEN** its video recording continues
- **AND** the missing sound is shown as a gap in sound
