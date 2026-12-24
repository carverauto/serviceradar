## ADDED Requirements

### Requirement: Users can browse cameras
The app SHALL list the cameras the user may view with search and filters, paged on the server, and SHALL show each camera's poster with its capture time and availability.

#### Scenario: Scoped viewer
- **GIVEN** a user granted cameras of one device group only
- **WHEN** they open Cameras
- **THEN** only that group's cameras appear

#### Scenario: No still available
- **WHEN** a camera has no recent still
- **THEN** its tile shows the availability state and the reason, not a stale image

### Requirement: Users can watch a camera live
The app SHALL play a camera's live stream over WebRTC, recover from network changes, and close the relay viewer session when the user leaves.

#### Scenario: Network change
- **WHEN** the phone moves from Wi-Fi to cellular during playback
- **THEN** playback resumes or the app offers a retry with the reason

#### Scenario: Live view disabled on the installation
- **GIVEN** WebRTC is disabled
- **WHEN** the user opens a camera
- **THEN** the app shows the poster and recordings and says live view is off

### Requirement: Camera walls work in the app
The app SHALL render `camera_grid` panels in any dashboard, with the wall's query, pinned order, paging and tour, using a tile count that fits the screen.

#### Scenario: Wall in a folder template
- **GIVEN** a "Gate wall" template opened at gate B12
- **WHEN** the wall renders on a phone
- **THEN** it shows B12's cameras, pinned cameras first, paged to fit the screen

### Requirement: The app limits its live sessions
The app SHALL hold live sessions only for visible tiles and at most four at once, and SHALL show posters in other tiles.
The app SHALL close a session when its tile leaves the screen, and SHALL close its sessions when it goes to the background without picture in picture.

#### Scenario: More than four visible tiles
- **GIVEN** a wall with six tiles visible on the screen
- **WHEN** the wall renders
- **THEN** four tiles play live and the other two show posters

#### Scenario: Tile scrolled away
- **WHEN** a live tile leaves the screen
- **THEN** its session closes

#### Scenario: App in the background
- **WHEN** the app goes to the background without picture in picture
- **THEN** its live sessions close

### Requirement: Live view reconnects with backoff
After a lost connection the app SHALL try again with growing pauses of at most 30 seconds, each with a random spread.

#### Scenario: Server restart
- **GIVEN** many phones watching cameras
- **WHEN** the server restarts
- **THEN** each phone retries after growing, randomly spread pauses of at most 30 seconds, so they do not all return at the same moment

### Requirement: Users can play recordings
The app SHALL play recordings and let the user move along the timeline, for users with recording permission.

#### Scenario: Seek past a gap
- **WHEN** the user seeks to a time with no recording
- **THEN** the app shows the gap and offers the next recorded time

### Requirement: Media playback uses scoped tickets
The system SHALL issue short-lived playback tickets bound to the user, grant, camera and time range, which authorize only reading that media.
A ticket MUST be rejected after expiry, for another camera or range, and once the grant is revoked, and MUST NOT appear in logs.
Every request made with a ticket (playlist, init segment, media segment) SHALL also check the user's current camera and recording permission (`CameraArchiveAccess`).
Timeline thumbnails SHALL be read with the app's bearer token through `GET /api/cameras/:camera_source_id/timeline/thumbnails/block/:id`, which SHALL check the same current permission on every request.
A ticket from a sign-in made with a password SHALL be rejected once the account may no longer sign in with a password. A ticket whose sign-in cannot be read SHALL get a temporary error, not a rejection.

#### Scenario: Account needs SSO while a recording plays
- **GIVEN** a user playing a recording with a ticket from a password sign-in
- **WHEN** the account needs SSO
- **THEN** the next playlist or segment request is rejected, before the ticket expires

#### Scenario: Ticket reused for another camera
- **WHEN** a ticket for one camera is used in a request for another
- **THEN** the request is rejected

#### Scenario: Permission removed during playback
- **GIVEN** a user playing a recording with a valid ticket
- **WHEN** an administrator removes the user's recording permission or the device-group grant for that camera
- **THEN** the next playlist, segment or thumbnail request is rejected, before the ticket expires
