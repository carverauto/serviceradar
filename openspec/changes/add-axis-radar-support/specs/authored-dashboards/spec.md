## ADDED Requirements

### Requirement: Panels reload on their refresh interval
An authored dashboard SHALL reload each panel whose refresh interval is above zero at that interval, but not more often than every 5 seconds, while the dashboard is open and its browser tab is visible. A panel SHALL NOT start a reload while its previous one is running. A camera grid is not reloaded by this interval: it reads its own pages and holds live video. Every reload SHALL check the viewer's access as when the dashboard was opened.

#### Scenario: Events table updates by itself
- **GIVEN** a table panel over `in:events` with a 5 second interval
- **WHEN** a matching event is stored while the dashboard is open
- **THEN** the event appears in the table without the viewer doing anything

#### Scenario: Hidden tab
- **WHEN** the browser tab is hidden
- **THEN** panels stop reloading
- **AND** the panels whose time passed meanwhile reload once when the tab is shown again, one after another

#### Scenario: Reload fails
- **WHEN** a reload returns an error
- **THEN** the panel keeps its last rows and shows that they could not be refreshed

#### Scenario: Camera grid next to a refreshing panel
- **WHEN** the refresh interval of a dashboard's panels passes
- **THEN** its camera grids keep their live video without a restart

#### Scenario: Access is withdrawn
- **WHEN** a viewer may no longer open the dashboard
- **THEN** the next reload takes them off it
