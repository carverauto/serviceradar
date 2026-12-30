## ADDED Requirements

### Requirement: Local passkeys are opt-in and follow current account policy
The system SHALL allow an administrator with `settings.auth.manage` to
enable local passkeys in Settings and through the authenticated policy API.
The default SHALL be off. Enrollment and sign-in MUST require an active,
locally managed account with a password, a policy allowing local sign-in and
an eligible configured HTTPS DNS origin. Emergency password login MUST NOT
confer passkey eligibility. SSO and password recovery MUST remain available
according to their existing policies.

#### Scenario: Administrator enables passkeys
- **GIVEN** a deployment with the feature disabled
- **WHEN** an authorized administrator enables it in Settings or through the policy API
- **THEN** eligible users can start enrollment from Profile and use the shared browser sign-in page

#### Scenario: Provider owns the account
- **GIVEN** an account linked to a provider even if it retains a local password
- **WHEN** the user attempts to enroll or use a local passkey
- **THEN** local passkey authentication is refused and provider login remains subject to provider policy

#### Scenario: No eligible relying party
- **WHEN** a user visits the installation by IP address or from an unsupported browser
- **THEN** only the existing applicable sign-in choices are offered

#### Scenario: No authority to use a passkey
- **WHEN** local access depends solely on an emergency override, the policy cannot be determined or the account has been disabled
- **THEN** enrollment and passkey sign-in are refused without changing emergency password behavior

### Requirement: Users control their passkeys
The system SHALL provide owner-only listing, enrollment, rename and removal
through Profile and authenticated JSON operations with shared Ash policies.
Enrollment MUST require fresh verification of the owner's local password
bound to that registration. Administrators with `settings.auth.manage` SHALL
be able to clear a user's credentials without enrolling on their behalf.

#### Scenario: Register and manage a credential
- **WHEN** an eligible user verifies their current password and completes browser registration
- **THEN** their Profile and the API show the same passkey label and timestamps
- **AND** renaming it changes the displayed label without changing the owner

#### Scenario: Open browser session alone
- **WHEN** a signed-in user attempts enrollment without fresh proof for this operation
- **THEN** the server creates no credential

#### Scenario: Remove a lost credential
- **WHEN** the owner removes a passkey or an authorized administrator clears that account's passkeys
- **THEN** the removed credentials can no longer complete sign-in
- **AND** Settings identifies Mobile Devices as the separate control for signing out an existing phone

#### Scenario: Password replacement races with enrollment
- **WHEN** a password change, reset or administrator replacement commits while registration is pending
- **THEN** the account has no passkeys from before that change and the pending registration cannot restore one
- **AND** normal password-change session and grant revocation still applies

### Requirement: Passkey sign-in retains local policy throughout OAuth
The system SHALL identify a verified passkey as a distinct local sign-in
method in browser sessions, audit records, grants and device listings.
It SHALL recheck local passkey policy at approval and token issuance,
including refresh. A mobile request MUST retain its existing consent,
installation isolation, idle and absolute limits, rotation and revocation.

#### Scenario: Browser sign-in for mobile
- **WHEN** the user completes a valid passkey sign-in for a pending mobile request
- **THEN** the normal consent page opens and identifies the account
- **AND** only approval and a valid PKCE exchange produce tokens for that installation

#### Scenario: Switch from a password to a passkey
- **GIVEN** the same local user previously authorized the installation with a password
- **WHEN** the user authorizes that installation again with a passkey
- **THEN** the new grant has the normal local limits and no provider session or provider token
- **AND** the previous grant no longer works

#### Scenario: Local policy changes
- **GIVEN** a pending authorization, unredeemed code or refresh token linked to passkey sign-in
- **WHEN** the feature is disabled, the user becomes provider-managed or local login is no longer permitted
- **THEN** no new approval or token is issued from that sign-in

#### Scenario: Temporary settings failure
- **WHEN** a passkey grant is refreshed while required settings are unavailable
- **THEN** the service issues nothing and reports temporary failure without consuming the refresh token

#### Scenario: Mobile grant revoked
- **WHEN** the owner revokes a phone signed in with a passkey
- **THEN** the phone's next authenticated request and refresh fail
- **AND** another installation and the user's enrolled credential remain independent
