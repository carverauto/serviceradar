## MODIFIED Requirements

### Requirement: Package dashboards stay reachable
The app SHALL list dashboard package instances in the catalog, SHALL draw an instance that has a mobile view natively and offer to open the full dashboard in the browser, and SHALL mark the others as web dashboards and open them in the system browser.
The app MUST NOT run code from a dashboard package.

#### Scenario: Open a package dashboard
- **GIVEN** a package dashboard without a mobile view
- **WHEN** the user taps it
- **THEN** the browser opens it on the same installation

#### Scenario: Map dashboard with a mobile view
- **GIVEN** a package whose mobile view has a map fed by an Arrow frame
- **WHEN** the user opens it
- **THEN** a native map shows the frame's points
- **AND** tapping a point shows its details and a link to the device in the app

#### Scenario: Map without internet access
- **WHEN** the phone reaches the installation but not the internet
- **THEN** points, labels and cluster counts appear over the app's own outline map

#### Scenario: Configured tile source
- **GIVEN** an administrator has set a tile source with its attribution
- **WHEN** a map opens
- **THEN** the phone loads tiles directly from that source and the attribution is visible

#### Scenario: Package updated while open
- **WHEN** the app asks for a panel that no longer exists after a package update
- **THEN** it reloads the dashboard and shows no data from another panel
