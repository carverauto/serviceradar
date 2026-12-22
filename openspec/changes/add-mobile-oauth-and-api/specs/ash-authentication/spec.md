## ADDED Requirements

### Requirement: Mobile sign-in uses the browser login
The system SHALL let the first-party public client `serviceradar-mobile` obtain tokens through `/oauth/authorize` with PKCE S256, authenticating the user with the same log-in page and policy as the web UI, whether or not MCP is enabled.
The redirect URI MUST be exactly the app's registered private-use URI. Consent MUST be shown on every authorization for this client. The apps MUST NOT collect a ServiceRadar or identity provider password.

#### Scenario: Local account
- **GIVEN** an installation with local log-in enabled and MCP disabled
- **WHEN** a user signs in from the app and approves
- **THEN** the app receives an access token and a refresh token for that user

#### Scenario: SSO
- **GIVEN** an installation that requires OIDC
- **WHEN** a user signs in from the app
- **THEN** the identity provider authenticates them in the system browser
- **AND** no local password prompt appears

#### Scenario: Signed-in browser and a repeat authorization
- **GIVEN** a browser session and an existing mobile grant
- **WHEN** an authorize request arrives for `serviceradar-mobile`
- **THEN** the consent page is shown before any code is issued

### Requirement: Each app installation has its own grant
The system SHALL keep one mobile grant per user and app installation, and SHALL let the user, or an administrator, list and revoke grants individually.
Revoking a grant MUST invalidate its refresh tokens and its unexpired access tokens on the next request.

Changing or resetting a user's password, or deactivating the user, MUST revoke all of that user's grants.

#### Scenario: Password changed
- **GIVEN** a user signed in on a phone
- **WHEN** their password is changed, by them or by an administrator
- **THEN** the phone's next API request and refresh are rejected

#### Scenario: Lost phone
- **GIVEN** a user signed in on a phone and a tablet
- **WHEN** they revoke the phone in Settings
- **THEN** the phone's next API request is rejected
- **AND** the tablet stays signed in

### Requirement: Mobile refresh survives a lost response
The system SHALL accept the immediately preceding refresh token for up to 60 seconds after rotation while its successor is unused, and SHALL revoke the token family on any other reuse.

#### Scenario: Response lost in transit
- **WHEN** a refresh succeeds on the server but the app never receives the response, and the app retries within 60 seconds
- **THEN** the app receives a working token pair
- **AND** the unused successor no longer works

#### Scenario: Retry overlaps a slow identity provider
- **GIVEN** an SSO grant whose identity provider accepts each refresh token once
- **WHEN** the app retries a refresh while the first attempt is still waiting for the identity provider
- **THEN** the identity provider never receives the same refresh token twice
- **AND** the app stays signed in

#### Scenario: Replay after the successor was used
- **WHEN** a rotated refresh token is presented after its successor was used
- **THEN** the request fails with `invalid_grant` and the family is revoked

### Requirement: Mobile sessions are bounded
The system SHALL enforce administrator-configured idle and absolute limits on mobile grants, stored in the database, and SHALL apply a separate, shorter absolute limit to SSO grants for which the identity provider issued no refresh token.
SSO grants with an IdP refresh token MUST keep verifying the IdP session on refresh, and back-channel logout MUST revoke matching mobile grants.

#### Scenario: IdP without refresh tokens
- **GIVEN** an SSO grant with no IdP refresh token and a limit of 24 hours
- **WHEN** 24 hours pass
- **THEN** refresh fails and the app asks the user to sign in again

#### Scenario: Back-channel logout
- **WHEN** the identity provider ends the session bound to a mobile grant
- **THEN** that grant is revoked
