## ADDED Requirements

### Requirement: UniFi Protect presets through the public API
The UniFi Protect plugin SHALL report PTZ cameras with presets and without hold-to-move, and SHALL send a camera to its home position or a numbered preset slot through the public UniFi Protect integration API.
The plugin SHALL NOT use undocumented controller calls to move a camera.

#### Scenario: Go home
- **WHEN** the plugin receives a home request for a PTZ camera
- **THEN** it asks the public API to move the camera to the home slot

#### Scenario: Hold-to-move requested
- **WHEN** the plugin receives a continuous move request
- **THEN** it reports that the camera does not support it and contacts nothing

#### Scenario: No API key
- **GIVEN** an assignment that signs in with a username and password only
- **WHEN** a preset is requested
- **THEN** the plugin reports that an API key is required
