## ADDED Requirements

### Requirement: Radars in the camera inventory
The system SHALL keep a radar as a camera source with `sensor_kind` `radar`, so that live viewing, stills, walls, recording and access grants apply to it as they do to a camera. A source without a kind SHALL be treated as a camera. `in:cameras` SHALL filter by `sensor_kind`.

#### Scenario: Radar on the camera page
- **GIVEN** an inventoried radar that offers an H.264 stream
- **WHEN** a permitted viewer opens it on `/cameras`
- **THEN** its live radar view plays and the tile is labelled Radar

#### Scenario: Selecting radars
- **WHEN** a user runs `in:cameras sensor_kind:radar`
- **THEN** only radars that the user may view are returned

#### Scenario: Unknown kind reported
- **GIVEN** a stored source with `sensor_kind` `radar`
- **WHEN** a plugin reports a value that is neither `camera` nor `radar`
- **THEN** the stored value does not change
