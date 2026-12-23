## ADDED Requirements

### Requirement: The SDK describes a mobile view as data
The SDK SHALL let an author describe a mobile view of a dashboard package as plain data, and the CLI SHALL include it in the built manifest.
A mobile view MUST NOT contain code. A package without one MUST build, import and render as before.

#### Scenario: Map from an existing frame
- **GIVEN** a package with an Arrow frame of sites
- **WHEN** the author adds a map panel that names the frame and its position fields
- **THEN** the phone shows the same rows as the web version without a second query in the package

#### Scenario: Exported dashboard
- **GIVEN** a dashboard built in the web editor, exported as JSON and within the published limits
- **WHEN** the author uses that file as the mobile view
- **THEN** the package imports without editing the file

#### Scenario: Filter
- **GIVEN** a map layer whose frame is filtered by a region variable
- **WHEN** the user picks a region
- **THEN** only that region's points are shown and the web version is unaffected

#### Scenario: New view under an old version number
- **WHEN** the author adds a mobile view and publishes under a version that is already installed
- **THEN** the server refuses and asks for a new version instead of reporting success

#### Scenario: Older server
- **WHEN** the author builds with `--no-mobile-view`
- **THEN** the manifest contains no `mobile_view` key

### Requirement: Mobile views are checked before they reach a phone
The CLI and the server SHALL refuse a mobile view that names an unknown frame, variable, panel type, layer type or link target, or that exceeds the published limits, and MUST name the panel and field.

#### Scenario: Unknown frame
- **WHEN** a map layer names a frame the manifest does not declare
- **THEN** `dashboard validate` fails and names the layer and the frame
- **AND** the server refuses the same package on every import path

### Requirement: Map panels cover common operational maps
A map panel SHALL support point, label, line and arc layers, clusters with sums, colour by value, size by number, zoom ranges, and a detail sheet with a link to a device, an alert or a dashboard.

#### Scenario: Clusters
- **GIVEN** a clustered layer that sums the number of devices down
- **WHEN** the map is zoomed out
- **THEN** each cluster shows how many points it holds and its sum, and splits when the user zooms in

#### Scenario: Too many points
- **WHEN** a frame's query matches more rows than the frame or the layer may hold
- **THEN** the map says that not all points are shown

### Requirement: Authors can preview the mobile view
`dashboard dev` SHALL show the mobile view at phone size with the package's sample frames, in light and dark mode.

#### Scenario: Edit and preview
- **WHEN** the author changes a layer's colour rule
- **THEN** the preview updates without publishing the package

### Requirement: Mobile views follow the package's access rules
The server SHALL give a mobile view and its data only to users who may open that package instance, and MUST run every query with the viewer's own SRQL permissions.
Clients MUST NOT be able to supply a query, and the server MUST NOT send an instance setting that holds a credential or an upstream address.

#### Scenario: Instance the user cannot open
- **WHEN** a user requests the mobile view of a private instance they cannot open
- **THEN** the answer is the same as for an instance that does not exist

#### Scenario: Disabled package
- **WHEN** a user requests the mobile view of a package that is disabled or revoked
- **THEN** the answer is the same as for a package that does not exist

#### Scenario: One frame not permitted
- **WHEN** a viewer may not query one of the frames
- **THEN** panels that use it report missing permission and the others show their data

### Requirement: The tile source key reaches only signed-in users
The system SHALL store the tile source key in `platform.mapbox_settings` as part of the tile address and SHALL send it only to signed-in users, because phones load tiles directly from the provider.
The settings page SHALL tell administrators to use a public key restricted at the provider, and that every signed-in user can read it.
The key MUST NOT appear in `/.well-known/serviceradar/mobile` or any other answer given without a sign-in, and MUST NOT appear in logs or audit text.

#### Scenario: Signed out
- **GIVEN** an administrator has set a tile source with a key
- **WHEN** a client without a sign-in reads `/.well-known/serviceradar/mobile` or any other unauthenticated route
- **THEN** the answer does not contain the key

#### Scenario: Logs and audit
- **WHEN** an administrator saves the tile source or a signed-in phone loads a map
- **THEN** neither the logs nor the audit text contain the key

### Requirement: Built-in dashboards have mobile views
Every dashboard package that ships with ServiceRadar SHALL include a mobile view.

#### Scenario: Default dashboard on a phone
- **GIVEN** an installation whose default dashboard is Service Availability
- **WHEN** a permitted user opens it in the app
- **THEN** availability, services that need attention and SLO risk are shown natively
