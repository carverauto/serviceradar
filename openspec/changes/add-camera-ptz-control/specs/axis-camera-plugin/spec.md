## ADDED Requirements

### Requirement: AXIS pan, tilt, zoom and presets through VAPIX
The AXIS plugin SHALL report mechanical PTZ support from the camera's VAPIX PTZ properties and SHALL answer PTZ requests for one camera of its assignment through the VAPIX PTZ API: list presets, continuous pan/tilt and zoom, stop, home and go to a named preset.
A PTZ request run SHALL NOT collect inventory. The plugin SHALL treat a successful HTTP status whose body reports an error as a failure.

#### Scenario: Hold to pan
- **WHEN** the plugin receives a move with pan -40
- **THEN** it requests a continuous move at that speed from the camera
- **AND** a following stop request stops pan, tilt and zoom

#### Scenario: Stop on a presets-only camera
- **GIVEN** a camera with presets but no pan/tilt or zoom control
- **WHEN** the plugin receives a stop while the camera travels to a preset
- **THEN** it asks the camera to stop

#### Scenario: Preset that cannot be requested
- **WHEN** a named preset is requested on a camera without presets, or without a preset id
- **THEN** the plugin reports `ptz_unsupported` and sends the camera nothing

#### Scenario: Error in a successful response
- **WHEN** the camera answers a preset request with status 200 and a body starting `Error:`
- **THEN** the plugin reports a failure

#### Scenario: Control queue enabled
- **GIVEN** the camera refuses the request because its PTZ control queue is enabled
- **THEN** the plugin reports that the control queue is enabled and does not join it

#### Scenario: Another camera at a known address
- **GIVEN** a request that carries the address found by an earlier run
- **WHEN** the camera there asks for a login under another Digest realm
- **THEN** the plugin sends it no login and reports that the camera was not found

#### Scenario: Digital-only PTZ
- **GIVEN** a fixed camera that offers only digital PTZ
- **WHEN** inventory is collected
- **THEN** the camera is not reported as PTZ
