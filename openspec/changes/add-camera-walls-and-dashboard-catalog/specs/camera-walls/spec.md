## ADDED Requirements

### Requirement: Camera walls are authored dashboards with camera grid panels
The system SHALL provide a `camera_grid` authored-dashboard panel type whose camera selection is an `in:cameras` SRQL query plus an optional ordered list of pinned cameras shown first, and SHALL treat any authored dashboard containing such a panel as a camera wall.
A camera grid SHALL offer page sizes of 1, 2, 4, 8, 9, 16, 25, 32, 36, 49 and 64 tiles, an optional tour interval that advances pages automatically, and a setting for whether offline cameras occupy tiles. A camera wall SHALL be able to carry other panel types beside its grids, and SHALL import and export through the portable definition format.

#### Scenario: Build a terminal wall
- **WHEN** a user creates a dashboard with a 16-tile camera grid querying `in:cameras group:T1`
- **THEN** the wall shows the first 16 matching cameras, pinned cameras first
- **AND** the user can page through the rest

#### Scenario: Tour
- **GIVEN** a camera grid with a 20-second tour interval over 64 cameras at 16 per page
- **WHEN** the wall is left open
- **THEN** it advances one page every 20 seconds and wraps after the fourth page

#### Scenario: Wall as code
- **WHEN** a wall definition with a camera grid is exported and imported into another installation
- **THEN** the imported wall renders the same query, pins and layout

### Requirement: Camera grids page on the server
A camera grid SHALL fetch only the cameras on the page being shown, using SRQL limit and offset or a cursor, and SHALL NOT load the full camera list into the page.

#### Scenario: Estate of 8,000 cameras
- **GIVEN** an installation with 8,000 cameras
- **WHEN** a user opens a 64-tile wall over all of them
- **THEN** the page loads 64 cameras and their posters
- **AND** paging fetches the next 64 on demand

### Requirement: The cameras page is a browser plus the user's default wall
The `/cameras` route SHALL open the user's default camera wall when they have one, and SHALL otherwise show a paged camera browser over every camera the user may view, with search by name, filters by vendor, availability, device group, tags and lifecycle state, sorting, and actions to open a camera, add selected cameras to a wall, tag selected cameras, and add selected cameras to or remove them from a device group.
The user SHALL be able to choose any wall they can view as their default.

#### Scenario: First visit
- **GIVEN** a user with no default wall
- **WHEN** they open `/cameras`
- **THEN** they see the camera browser, paged, with posters

#### Scenario: Choose a default wall
- **WHEN** the user marks "Terminal 1 Security" as their default wall
- **THEN** `/cameras` opens that wall from then on

#### Scenario: Bulk organise
- **WHEN** a user with device group assignment permission selects 40 cameras in the browser and adds them to device group "Gate B12"
- **THEN** those cameras' devices become members of that group, keeping their other memberships
- **AND** walls querying that group show them

### Requirement: The dashboard camera card shows what the user chose
The `/dashboard` Camera Operations card SHALL show tiles from a camera wall or an `in:cameras` query the user picks and stores as a personal preference, and SHALL fall back to the user's default wall, then to the first cameras the user may view by name.
The card's totals and per-state counts MUST cover every camera the user is authorized to view, computed through the authorized read path, not a capped sample.

#### Scenario: Pick the card's cameras
- **WHEN** a user sets the card to their "Entrances" wall
- **THEN** the card's tiles come from that wall

#### Scenario: Counts above 100 cameras
- **GIVEN** 250 cameras the user may view, 30 of them offline
- **WHEN** the card renders
- **THEN** it reports 250 total and 30 offline

### Requirement: The server issues a live budget per viewer
The system SHALL enforce, when a relay viewer session is opened, a per-viewer limit on concurrent live camera sessions, set in camera settings stored in the database, and SHALL refuse an open beyond that limit with a distinguishable `live_budget_exhausted` error.
The host SHALL expose the viewer's current budget to first-party pages and dashboard packages.

#### Scenario: Budget reached
- **GIVEN** a per-viewer limit of 16 and a user already holding 16 live sessions across tabs
- **WHEN** another tile asks for a live session
- **THEN** the open is refused with `live_budget_exhausted`
- **AND** that tile shows a poster and the reason

### Requirement: Only visible tiles hold live sessions
A camera grid SHALL hold live sessions only for tiles inside the viewport and inside the live budget, SHALL release a tile's session after the hidden-tab grace period once it leaves the viewport or its page, and SHALL show a snapshot poster in every other tile.
A tile SHALL request the lowest relay-eligible stream profile whose resolution covers the tile's rendered size.

#### Scenario: 64-tile page with a budget of 16
- **WHEN** a user opens a 64-tile page with a live budget of 16
- **THEN** at most 16 tiles play live and the rest show posters
- **AND** the user can promote a poster tile to live, which demotes the least recently focused live tile

#### Scenario: Scrolling the browser
- **WHEN** tiles scroll out of view
- **THEN** their live sessions close after the grace period

### Requirement: Cameras provide snapshot posters
The system SHALL serve a recent still image for any camera the user may view, taken from an active relay session's latest keyframe, else a recording thumbnail within the freshness window, else an edge snapshot requested through the camera's agent, cached and rate-limited per camera.
A poster SHALL show its capture time, and a camera with no available still SHALL show its availability state instead.

#### Scenario: Camera not being watched or recorded
- **GIVEN** a camera with no live session and no recent recording
- **WHEN** a wall shows it as a poster
- **THEN** the poster comes from an edge snapshot taken through the camera's agent
- **AND** further requests within the rate limit reuse the cached still

### Requirement: SRQL selects cameras by device attributes
SRQL `in:cameras` SHALL filter on the owning device's tags, device group (matching a device that is a member of the group or any of its descendants, through any of its memberships), region and model, and on the camera lifecycle state, in addition to the existing camera fields, and SHALL return results only for cameras the actor may view.

#### Scenario: Cameras under an airport
- **WHEN** a user queries `in:cameras group:ORD`
- **THEN** cameras on devices in ORD and every group under it are returned

#### Scenario: Camera in several groups
- **GIVEN** a camera whose device belongs to "Gate B12" (under ORD) and to "Entrance cameras"
- **WHEN** a user queries `in:cameras group:"Entrance cameras"` or `in:cameras group:ORD`
- **THEN** the camera is returned by both queries

#### Scenario: Unauthorized cameras are absent
- **GIVEN** a user who may view only the cameras of group "Gate B12"
- **WHEN** they query `in:cameras`
- **THEN** only Gate B12's cameras are returned

### Requirement: Camera viewing can be scoped by device group grants
The system SHALL authorize a user to list, stream and view posters of a camera when they hold fleet-wide `devices.cameras.view` or a device group grant conferring `devices.cameras.view` on any group the camera's device belongs to or an ancestor of one, and SHALL authorize viewing its recordings the same way with `devices.cameras.recordings.view`.
Every camera surface (walls, browser, dashboard card, recordings, relay open, posters, SRQL and dashboard package camera APIs) MUST apply the same check on the server.

#### Scenario: Gate security team
- **GIVEN** a user group granted `devices.cameras.view` on device group "Gate B12" and holding no fleet-wide camera permission
- **WHEN** a member opens a wall over all cameras
- **THEN** the wall shows only Gate B12's cameras
- **AND** a direct relay open for another camera is refused

#### Scenario: Fleet-wide viewers are unaffected
- **GIVEN** a user with fleet-wide `devices.cameras.view` and no grants
- **WHEN** they open any wall
- **THEN** they see every camera exactly as before this change
