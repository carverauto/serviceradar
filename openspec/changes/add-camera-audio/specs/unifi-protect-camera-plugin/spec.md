## ADDED Requirements

### Requirement: Protect sound capability and talkback
The UniFi Protect plugin SHALL report each camera's microphone and speaker from the controller's public feature flags, and SHALL create a talkback session for one camera of its assignment on request, returning the address, codec and sampling rate to the agent only.
The plugin SHALL report a speaker only when the assignment has an API key. A talkback request run SHALL NOT collect inventory.

#### Scenario: Doorbell
- **WHEN** the controller reports a camera with a microphone and a speaker to an assignment with an API key
- **THEN** the camera descriptor reports both

#### Scenario: Talkback already in progress
- **WHEN** the controller answers a talkback request with status 409
- **THEN** the plugin reports that the camera is in use elsewhere
