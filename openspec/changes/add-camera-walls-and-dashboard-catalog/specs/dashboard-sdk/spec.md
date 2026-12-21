## ADDED Requirements

### Requirement: Packages resolve camera sets through the host
The host camera API SHALL resolve a camera set for a package from an `in:cameras` query, a camera wall id or a dashboard folder id, returning one page at a time with a cursor, and the SDK SHALL expose it as `useCameraSet` with TypeScript types.
The host MUST return only cameras the viewer may view, applying the same default lifecycle rule as first-party camera views (retired cameras excluded, missing cameras included with their missing state and not counted as available), and MUST evaluate the query on the server with the viewer's permissions.

#### Scenario: Package lists a terminal's cameras
- **WHEN** a package resolves the set `in:cameras group:T1` with a page size of 25
- **THEN** it receives the first 25 authorized, non-retired cameras and a cursor for the next page

#### Scenario: Retired camera excluded
- **GIVEN** a camera whose device was deleted
- **WHEN** a package resolves any set containing it
- **THEN** the camera is not returned

#### Scenario: Missing camera listed with its state
- **GIVEN** a camera marked missing and inside the grace window
- **WHEN** a package resolves a set containing it
- **THEN** the camera is returned with its missing state, as on the first-party wall

### Requirement: Packages can render a saved camera wall
The host camera API SHALL render a saved camera wall into an element a package supplies, using the same grid, paging, tours, live budget and posters as first-party pages, and the SDK SHALL expose it as `<CameraWall wallId>`.

#### Scenario: Wall inside a package dashboard
- **WHEN** a package mounts `<CameraWall>` with a wall the viewer can see beside its own charts
- **THEN** the wall renders and pages as it does on `/cameras`
- **AND** destroying the package closes every session the wall opened

### Requirement: Packages can play recordings through a host capability
The dashboard platform SHALL let a package that declares `camera.recordings.view` render the host timeline player for a camera and time range into an element it supplies, and the SDK SHALL expose it as `<CameraPlayback>` and `useCameraPlayback`.
The host SHALL refuse the call for packages without the capability and SHALL authorize each request with the viewer's recording view permission.

#### Scenario: Incident drill-down
- **GIVEN** a package declaring `camera.recordings.view`
- **WHEN** a viewer with recording permission opens an incident in it
- **THEN** the package shows the camera's footage for the incident window in the host player

#### Scenario: Capability not declared
- **WHEN** a package without `camera.recordings.view` asks for playback
- **THEN** the host refuses and loads no media

### Requirement: Packages can show snapshot posters through a host capability
The dashboard platform SHALL let a package that declares `camera.snapshot.view` show a camera's poster through the host, and the SDK SHALL expose it as `<CameraPoster>`. `<CameraTile>` SHALL show a poster while it is not live when the package declares the capability.

#### Scenario: Tile over budget
- **GIVEN** a package declaring `camera.snapshot.view` whose viewer has no live budget left
- **WHEN** a tile cannot go live
- **THEN** it shows the camera's poster with its capture time

### Requirement: SDK camera grids follow the server's live budget
The SDK `CameraGrid` SHALL read the viewer's live budget from the host, SHALL page and virtualise its tiles, and SHALL hold live sessions only for visible tiles within that budget. When the host issues no budget, the SDK SHALL fall back to nine live tiles.

#### Scenario: Budget from the host
- **GIVEN** the host reports a live budget of 16
- **WHEN** a package renders a `CameraGrid` of 36 cameras
- **THEN** at most 16 visible tiles play live and the others show posters or placeholders

#### Scenario: Older host
- **WHEN** the SDK runs on a host that does not report a budget
- **THEN** `CameraGrid` allows up to nine live tiles as before

### Requirement: The dev harness mocks every camera API
The dashboard dev harness SHALL mock camera sets with paging, walls, playback, posters and the live budget, so a package using them runs offline.

#### Scenario: Offline wall
- **WHEN** a package using `useCameraSet`, `<CameraWall>` and `<CameraPlayback>` runs in the harness with no ServiceRadar reachable
- **THEN** each renders mock data and reports its normal states

### Requirement: A reference camera dashboard proves the API end to end
The project SHALL ship a reference dashboard package built with the SDK that mixes a camera wall, a paged camera grid, recordings playback and non-camera panels, and SHALL validate it in the `demo` namespace before release.

#### Scenario: Validation in demo
- **WHEN** the reference dashboard is opened in `demo`
- **THEN** at least two UniFi Protect streams play concurrently through it
- **AND** after the user navigates away, relay viewer session counts return to their prior value, checked on the server rather than in the UI
