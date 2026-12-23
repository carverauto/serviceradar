## ADDED Requirements

### Requirement: Users connect to any installation by URL
The app SHALL ask for the installation URL on first launch, verify it through the discovery document, and save it before sign-in, treating cloud and self-hosted installations the same way.
The app MUST require HTTPS and MUST NOT offer a way to ignore certificate errors. It SHALL trust certificate authorities installed on the device.

#### Scenario: First launch
- **WHEN** a user enters `serviceradar.example.com`
- **THEN** the app resolves it to `https://serviceradar.example.com`, verifies it and offers sign-in
- **AND** later launches do not ask for the URL again

#### Scenario: Not a ServiceRadar host
- **WHEN** the URL answers without a valid discovery document
- **THEN** the app says the address is not a ServiceRadar installation and saves nothing

#### Scenario: Private certificate authority
- **GIVEN** an installation whose certificate comes from a CA installed on the device
- **WHEN** the user connects
- **THEN** the connection succeeds

### Requirement: Users sign in with their normal account
The app SHALL sign users in through the system browser with either their local account or SSO, as the installation is configured, and SHALL keep them signed in across restarts until the session ends or is revoked.

#### Scenario: Session revoked
- **WHEN** an administrator revokes the device
- **THEN** the app returns to sign-in for that installation, says why, and deletes its cached data

#### Scenario: Concurrent requests with an expired token
- **WHEN** several requests need a new access token at once
- **THEN** the app sends one refresh and all requests continue

### Requirement: Several installations can be saved
The app SHALL let a user save, switch between and remove installations, keeping credentials and cached data separate for each.

#### Scenario: Switch
- **GIVEN** two saved, signed-in installations
- **WHEN** the user switches
- **THEN** no data from the first appears in the second

#### Scenario: Remove
- **WHEN** the user removes an installation
- **THEN** its grant is revoked when reachable, and its tokens and cache are deleted either way

### Requirement: Credentials and cached data are protected
The app SHALL store tokens in hardware-backed platform storage excluded from backups, SHALL encrypt cached responses, and SHALL offer a biometric or device-passcode lock.
The app MUST NOT write tokens or response bodies to logs.

#### Scenario: Biometric lock
- **GIVEN** the lock is enabled
- **WHEN** the app returns from the background after the lock delay
- **THEN** content stays hidden until the user authenticates

### Requirement: The interface follows permissions and features
The app SHALL show only areas the user may use on that installation, and SHALL state the reason when an area is permitted but unavailable.

#### Scenario: No camera permission
- **GIVEN** a user without any camera view permission
- **WHEN** they sign in
- **THEN** the Cameras tab is absent

### Requirement: Offline state is visible
The app SHALL show the last cached content with its age when the installation is unreachable, and MUST NOT present cached status as current.

#### Scenario: Connection lost
- **WHEN** the installation becomes unreachable
- **THEN** the app marks the content as offline with the time it was last updated

### Requirement: Mismatched versions are explained
The app SHALL compare the installation's API level with the range it supports and SHALL tell the user whether the app or the server needs an update.

#### Scenario: Older server
- **WHEN** the installation's API level is below the supported range
- **THEN** the app says the server must be upgraded and does not attempt sign-in

### Requirement: The apps link to the pages of their maker
The app SHALL show its version and link to the ServiceRadar privacy policy, terms of service and support page from the account menu. It SHALL link to the privacy policy and the support page before the first sign-in.
These links SHALL lead to serviceradar.cloud for every installation, because the maker of the app answers for them and not the operator of the installation.

#### Scenario: Before the first sign-in
- **WHEN** a user opens the app for the first time
- **THEN** the first screen links to the privacy policy and the support page

#### Scenario: Signed in to a self-hosted installation
- **WHEN** the user opens "About ServiceRadar" in the account menu
- **THEN** the app shows its version and the three links
- **AND** each link opens the page on serviceradar.cloud in the browser

#### Scenario: Page does not open
- **WHEN** no browser opens the page
- **THEN** the app says that the page could not be opened

### Requirement: The app is accessible
The app SHALL support screen readers, system text scaling, light and dark appearance, and SHALL convey status by text or shape as well as colour.

#### Scenario: Largest text size
- **WHEN** the system text size is at its largest setting
- **THEN** every core screen remains readable and operable
