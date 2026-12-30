## ADDED Requirements

### Requirement: A scanned installation address fills Connect
The Flutter app on iOS and Android SHALL offer **Scan a code** alongside
manual address entry. It SHALL decode a single HTTPS base URL locally,
display the complete normalized destination and wait for explicit user
confirmation before contacting it. The scanner MUST NOT save images, change
device trust or activate a saved installation on its own.

#### Scenario: Review before connecting
- **WHEN** a user scans an installation address with a port and path prefix
- **THEN** Connect shows the host, port and prefix for review or editing
- **AND** discovery begins only after the user chooses Connect

#### Scenario: Unusable code or camera
- **WHEN** the user cancels, denies camera access or scans a malformed URL, a non-HTTPS URL or one with credentials, a query or a fragment
- **THEN** the camera stops and the user can enter an address manually
- **AND** the app sends no request and changes no saved installation

#### Scenario: Lock while scanning
- **WHEN** the phone locks or the app enters the background while scanning
- **THEN** capture stops and returning to the app honors App Lock
- **AND** no pending scan starts a connection

### Requirement: Scanning uses the existing mobile authorization flow
The app SHALL perform the same verified discovery and system-browser sign-in
for a confirmed scan as for a typed address. It MUST preserve the exact
registered callback, mobile client and scope, state checks, PKCE S256,
installation identity, secure storage and explicit consent. The app MUST
NOT collect account credentials or exchange a QR code for a session.

#### Scenario: Local sign-in from a saved installation
- **WHEN** a scan matches an existing installation and the user confirms it
- **THEN** the user can switch accounts or continue with the saved hint
- **AND** successful browser authorization reuses that installation without changing another installation's data

#### Scenario: SSO or an already signed-in browser
- **WHEN** the user confirms a scan and discovery permits sign-in
- **THEN** the normal browser flow applies the installation's policy and provider requirements
- **AND** the user sees the account and approves the mobile request before a code is issued

#### Scenario: Authorization interrupted
- **WHEN** consent is denied, the browser closes or the callback does not match the pending attempt
- **THEN** the app establishes no new session and preserves the previous installation

#### Scenario: Discovery refused
- **WHEN** discovery reports passive proxy mode, an incompatible API level or an unexpected OAuth client, scope, redirect or off-site endpoint
- **THEN** the app explains the problem and opens no authorization request

### Requirement: Private installations use existing platform trust
The app SHALL require verified HTTPS for scanned and typed addresses. It
MUST preserve the existing trust checks for discovery, sign-in, API calls
and media. A connection failure MUST NOT offer an option to skip validation.

#### Scenario: Private trust is configured
- **GIVEN** a private certificate chain and matching address accepted by the device transports and browser
- **WHEN** a user connects
- **THEN** the same browser authorization is available as on a publicly trusted installation

#### Scenario: A component cannot verify the certificate
- **WHEN** discovery or the browser fails certificate validation
- **THEN** the sign-in cannot complete through that connection
- **AND** the user can correct the address or ask the administrator to configure trust
