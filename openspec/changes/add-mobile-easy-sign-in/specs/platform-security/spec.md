## ADDED Requirements

### Requirement: WebAuthn ceremonies have a single verified outcome
The system SHALL use the browser Web Authentication API and a maintained
server library to verify registration and sign-in. It MUST require user
verification, the exact configured HTTPS origin and relying party ID, and
a fresh, expiring, single-use challenge bound to its browser and purpose.
Enrollment MUST also bind the account and fresh proof. Challenge consumption
MUST be atomic across replicas. The server MUST NOT hold private key material.

#### Scenario: Finish on another replica
- **WHEN** two replicas receive valid completions of one challenge from the initiating browser
- **THEN** exactly one completion succeeds and only one credential or session is established

#### Scenario: Verification fails
- **WHEN** an operation has expired, belongs to a different browser or purpose, lacks user presence or user verification, or names another origin, port, relying party or owner
- **THEN** it creates no credential or session

#### Scenario: Unknown or removed credential
- **WHEN** an assertion cannot be verified against the active credential and its owner
- **THEN** sign-in fails without revealing whether the account exists

### Requirement: Settings and authentication enforce separate access boundaries
The system SHALL protect setup and passkey management with interactive
authentication, current permissions, ownership checks and CSRF protection
for browser requests. Pre-login options and completion SHALL use the browser
session, CSRF protection and sign-in limits. They MUST NOT authorize management
operations or issue OAuth tokens directly.

#### Scenario: Management permission removed
- **GIVEN** the administrator's Settings page remains open after losing `settings.auth.manage`
- **WHEN** the person tries to change policy or clear another user's credentials from the page or API
- **THEN** the operation is refused and stored data stays unchanged

#### Scenario: Another account or non-interactive caller
- **WHEN** one user addresses another user's personal credential or a mobile, CLI, OAuth or API-key client requests management
- **THEN** the request cannot list or change any credential

#### Scenario: Missing browser proof
- **WHEN** the browser posts ceremony data without its session or required CSRF proof
- **THEN** the request is refused before a session or credential is created

### Requirement: Passkey operations honor lockout and audit rules
The system SHALL use the shared rate limiter, active account lockout checks
and security event path. Enrollment password checks MUST use existing local
password controls. Audit records SHALL distinguish the operation, outcome
and actor when known. Logs and events MUST exclude raw QR content, credentials,
assertions, challenge values, personal labels and session or token material.

#### Scenario: Repeated requests
- **WHEN** options or completion requests exceed the configured sign-in limits
- **THEN** the request is throttled before expensive verification and the caller receives retry guidance

#### Scenario: Lockout during sign-in
- **WHEN** a lockout is in effect for the resolved account before completion
- **THEN** the passkey does not establish a session and the reason is recorded for operators

#### Scenario: Cancelled or unidentified attempt
- **WHEN** a person cancels the browser prompt or supplies no verifiable account identity
- **THEN** an unrelated account accumulates no failures

#### Scenario: Credential or policy changes
- **WHEN** a passkey is added, renamed, removed or cleared, or the policy changes
- **THEN** the security event records the action, actor and affected account where applicable without exposing verification data
