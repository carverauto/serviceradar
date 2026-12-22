## ADDED Requirements

### Requirement: AXIS pan, tilt, zoom and presets through VAPIX
The AXIS plugin SHALL report mechanical PTZ support from the camera's VAPIX PTZ properties and SHALL answer PTZ requests for one camera of its assignment through the VAPIX PTZ API: list presets, continuous pan/tilt and zoom, stop, home and go to a named preset.
A PTZ request run SHALL NOT collect inventory. The plugin SHALL treat a successful HTTP status whose body reports an error as a failure.

#### Scenario: Hold to pan
- **WHEN** the plugin receives a move with pan -40
- **THEN** it requests a continuous move at that speed from the camera
- **AND** a following stop request sets pan, tilt and zoom speed to zero

#### Scenario: Error in a successful response
- **WHEN** the camera answers a preset request with status 200 and a body starting `Error:`
- **THEN** the plugin reports a failure

#### Scenario: Control queue enabled
- **GIVEN** the camera refuses the request because its PTZ control queue is enabled
- **THEN** the plugin reports that the control queue is enabled and does not join it

#### Scenario: Digital-only PTZ
- **GIVEN** a fixed camera that offers only digital PTZ
- **WHEN** inventory is collected
- **THEN** the camera is not reported as PTZ
