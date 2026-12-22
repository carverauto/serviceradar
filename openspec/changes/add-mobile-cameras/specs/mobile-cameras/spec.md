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

### Requirement: Live sessions stay within budget
The app SHALL hold live sessions only for visible tiles, within the smaller of the server's live budget and the device limit, and SHALL show posters in other tiles.

#### Scenario: Budget exhausted elsewhere
- **GIVEN** the user's budget is in use in a web browser
- **WHEN** they open a wall in the app
- **THEN** tiles show posters and say the live limit is reached

#### Scenario: App in the background
- **WHEN** the app goes to the background without picture in picture
- **THEN** its live sessions close

### Requirement: Users can play recordings
The app SHALL play recordings and let the user move along the timeline, for users with recording permission.

#### Scenario: Seek past a gap
- **WHEN** the user seeks to a time with no recording
- **THEN** the app shows the gap and offers the next recorded time

### Requirement: Media playback uses scoped tickets
The system SHALL issue short-lived playback tickets bound to the user, grant, camera and time range, which authorize only reading that media.
A ticket MUST be rejected after expiry, for another camera or range, and once the grant is revoked, and MUST NOT appear in logs.

#### Scenario: Ticket reused for another camera
- **WHEN** a ticket for one camera is used in a request for another
- **THEN** the request is rejected
