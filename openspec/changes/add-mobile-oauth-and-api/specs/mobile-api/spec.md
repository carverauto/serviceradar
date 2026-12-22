## ADDED Requirements

### Requirement: Installations are discoverable by URL
The system SHALL serve an unauthenticated discovery document at `/.well-known/serviceradar/mobile` that identifies the host as ServiceRadar and gives the mobile API level, the OAuth endpoints and whether mobile sign-in is available, with a reason when it is not.
The document MUST NOT include the software version, user information or inventory.

#### Scenario: Valid installation
- **WHEN** the app fetches the document from a ServiceRadar URL
- **THEN** it can start sign-in with no other configuration

#### Scenario: Sign-in unavailable
- **GIVEN** an installation in passive proxy mode
- **WHEN** the app fetches the document
- **THEN** it reports mobile sign-in as unavailable and why

### Requirement: Mobile tokens reach only listed routes
The system SHALL confine a token with the `mobile` scope to an explicit allowlist of methods and routes, in addition to the user's RBAC permissions, and SHALL reject every other route.

#### Scenario: Administrator's phone
- **GIVEN** an administrator signed in on the app
- **WHEN** their mobile token is used against an `/api/admin` route
- **THEN** the request is rejected with `insufficient_scope`

#### Scenario: Listed mutation
- **GIVEN** a user allowed to acknowledge alerts
- **WHEN** the app acknowledges an alert
- **THEN** the request succeeds and is attributed to that user

### Requirement: Bootstrap describes what the user can do
The system SHALL return, from one authenticated request, the current user, their effective permissions, the features available on the installation and the user's home dashboard.

#### Scenario: Installation without StarRocks
- **GIVEN** an installation where flows are unavailable
- **WHEN** the app requests bootstrap
- **THEN** the flows feature is reported unavailable with its reason

### Requirement: Dashboards and folders are readable as JSON
The system SHALL expose the dashboard catalog over JSON: one folder level at a time with breadcrumbs, paged search returning folder paths, the user's favourites, and dashboard definitions with layout, panels and resolved variables.
Every response MUST apply the same visibility, inherited folder access and private-dashboard rules as the web hub, through the same catalog code.

#### Scenario: Browse one level
- **WHEN** the app requests a folder
- **THEN** the response holds that folder's visible child folders and dashboards and its breadcrumbs
- **AND** it does not hold deeper levels

#### Scenario: Private dashboard in a granted folder
- **GIVEN** a user with inherited access to a folder that holds another user's private dashboard
- **WHEN** the app lists, searches or opens it
- **THEN** the private dashboard is not returned

#### Scenario: Directly shared dashboard in a hidden folder
- **GIVEN** a dashboard shared with a user who cannot see its folder
- **WHEN** the app lists the root
- **THEN** the dashboard is listed there without naming the hidden folder

### Requirement: The server evaluates dashboard panels
The system SHALL return a panel's evaluated data, applying viewer variable choices, folder variables, folder templates and the panel's data binding, in a typed form that a client renders without parsing SRQL.
A panel that fails MUST return its own error without failing other panels.

#### Scenario: Template opened at a folder
- **GIVEN** a folder template and a folder that sets `gate` to `B12`
- **WHEN** the app requests the template's panel at that folder
- **THEN** the data matches what the web UI shows for the same folder

#### Scenario: Unsupported query
- **GIVEN** a dashboard with one panel over an entity the user cannot query
- **WHEN** the app loads the dashboard
- **THEN** that panel reports `forbidden` and the others return data

### Requirement: Server and apps share contract fixtures
The repository SHALL hold one set of synthetic API response fixtures that the server's tests generate and that both apps' tests decode, and SHALL fail a build when the committed fixtures differ from what the server renders.

#### Scenario: Field renamed on the server
- **WHEN** a server change renames a response field without updating the fixtures
- **THEN** the fixture diff test fails
