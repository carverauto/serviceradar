## ADDED Requirements

### Requirement: Mobile setup provides only the configured installation address
The system SHALL expose the canonical HTTPS installation address through
`GET /api/v1/mobile-devices/setup` for an authenticated interactive user.
Settings and the JSON endpoint SHALL share the availability, authorization
and URL validation rules. The QR payload MUST equal the displayed URL.
Generating it MUST NOT create a grant or disclose any credentials, user
information, trust material or account hints.

#### Scenario: User adds a phone from Mobile Devices
- **GIVEN** mobile sign-in is available at a configured HTTPS base with a port and path
- **WHEN** a user selects Add a phone or reads the setup API
- **THEN** the QR decodes to the same complete address returned as `server_url`
- **AND** the mobile device list and the user's grants do not change

#### Scenario: Administrator views another user's devices
- **WHEN** an administrator requests setup from the all-users view
- **THEN** the code carries the same address as in the personal view
- **AND** scanning it cannot sign the phone in as either person

#### Scenario: Unavailable setup
- **WHEN** the configured URL is invalid, mobile sign-in is disabled or settings cannot be read
- **THEN** Settings explains the problem and the API returns a corresponding error without an address
- **AND** no request-supplied address is substituted

#### Scenario: Management access stays interactive
- **WHEN** an anonymous client, API key, CLI token or mobile bearer requests the setup endpoint
- **THEN** access is refused even if the token belongs to an administrator
- **AND** the existing public mobile discovery document remains available under its normal policy
