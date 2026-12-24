## ADDED Requirements

### Requirement: The app browses the dashboard folder tree
The app SHALL present the hierarchical dashboard catalog one folder level at a time with breadcrumbs, SHALL search all folders and dashboards the user can see with their folder paths, and SHALL list folder templates in each folder where they apply.

#### Scenario: Navigate to a gate
- **GIVEN** folders Region, Airport, Terminal and Gate
- **WHEN** the user opens each in turn
- **THEN** breadcrumbs show the path and each segment is a link back
- **AND** only opened levels are fetched

#### Scenario: Template at a folder
- **GIVEN** a "Gate overview" template and gate folder B12
- **WHEN** the user opens the template in B12, leaves and returns from recents
- **THEN** it opens with B12's variables both times

#### Scenario: Favourite set on the web
- **WHEN** a user marks a dashboard as a favourite in the web UI
- **THEN** the app lists it under favourites

#### Scenario: Search
- **WHEN** the user searches "B12"
- **THEN** matching folders and dashboards appear with their paths, paged

### Requirement: Authored dashboards render natively
The app SHALL render every authored dashboard panel type with native views, let the user change dashboard variables and time range, and adapt the layout to the screen without changing the stored dashboard.
A panel type the app does not know MUST show a placeholder that names it, and the other panels MUST still render.

#### Scenario: Phone layout
- **WHEN** a dashboard with a multi-column grid opens on a phone
- **THEN** panels appear in one column in layout order

#### Scenario: Newer panel type
- **GIVEN** a server with a panel type added after the app was built
- **WHEN** the dashboard opens
- **THEN** that panel shows a placeholder and an option to open the dashboard in the browser

### Requirement: Package dashboards stay reachable
The app SHALL list dashboard package instances in the catalog, mark them as web dashboards, and open them in the system browser.

#### Scenario: Open a package dashboard
- **WHEN** the user taps a package dashboard
- **THEN** the browser opens it on the same installation

### Requirement: Users can find and inspect devices
The app SHALL search and filter devices on the server and SHALL show a device's identity, availability, interfaces, metrics and related alerts, logs and cameras, subject to permission.

#### Scenario: Find by address
- **WHEN** the user searches for `192.0.2.10`
- **THEN** the matching device is listed and opens to its detail

#### Scenario: Look at the traffic of a port
- **GIVEN** a switch with ports that are up, ports that are down and ports that nobody uses
- **WHEN** the user opens the list of its ports
- **THEN** the list shows the ports that are up, in the order of their numbers, and a tap on one opens its traffic
- **AND** the ports that are down are one choice away, apart from the ones that nobody uses

### Requirement: Users can explore observability data
The app SHALL provide logs, events, traces, metrics and flows with time range, filters and paging, backed by SRQL, and SHALL let the user view and edit the query.

#### Scenario: Filter then edit
- **WHEN** the user sets severity to error and opens the query editor
- **THEN** the editor shows an SRQL query containing that filter

#### Scenario: Flows unavailable
- **GIVEN** an installation without StarRocks
- **WHEN** the user opens flows
- **THEN** the app says flows require StarRocks and shows no stale rows

### Requirement: Users can act on alerts
The app SHALL let a permitted user acknowledge, snooze, unsnooze and resolve an alert through `POST /api/mobile/v1/alerts/:id/{acknowledge,snooze,unsnooze,resolve}`, and SHALL show the result the server recorded.

#### Scenario: Already acknowledged
- **GIVEN** an alert another operator just acknowledged
- **WHEN** the user acknowledges it
- **THEN** the app shows who acknowledged it instead of reporting a failure

#### Scenario: No connection
- **WHEN** an action cannot reach the server
- **THEN** the app reports that it was not applied and does not queue it
