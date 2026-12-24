## ADDED Requirements

### Requirement: AXIS sound capability
The AXIS plugin SHALL report a camera's microphone and speaker from the VAPIX audio properties, in a request separate from identity discovery.
A failed or incomplete read SHALL produce no report rather than a report without sound.

#### Scenario: Microphone only
- **WHEN** the audio properties show an audio input and no audio output
- **THEN** the camera descriptor reports a microphone and no speaker

#### Scenario: Audio properties cannot be read
- **WHEN** the request for audio properties fails
- **THEN** the camera is still reported
- **AND** its descriptor has no sound report
