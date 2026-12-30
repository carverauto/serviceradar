## ADDED Requirements

### Requirement: Dashboard links can be copied without transferring a session
The app SHALL offer **Copy link** for an authorized dashboard with a valid
web destination. It SHALL keep supported panels in the app, keep explicit
browser navigation available and explain that the browser may require its
own sign-in. It MUST build the link for the active installation only and
MUST NOT copy authentication material, panel data or arbitrary query values.

#### Scenario: Open a supported dashboard
- **WHEN** a signed-in user views an authored dashboard or a package with a mobile view
- **THEN** supported panels load using the existing mobile session
- **AND** copying the dashboard link starts no browser or sign-in flow

#### Scenario: Share a web destination
- **WHEN** the user chooses Copy link for a web-only package or a dashboard with an unsupported panel
- **THEN** the app copies the canonical dashboard URL and only its applicable folder context
- **AND** a recipient must have independent access to view it

#### Scenario: Invalid or stale destination
- **WHEN** a path points to a different origin, carries unexpected parameters or belongs to a different installation
- **THEN** the app offers no copy action for that path and leaves the clipboard unchanged
