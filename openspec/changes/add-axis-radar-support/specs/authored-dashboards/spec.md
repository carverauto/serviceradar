## ADDED Requirements

### Requirement: Panels reload on their refresh interval
An authored dashboard SHALL reload each panel whose refresh interval is above zero at that interval, but not more often than every 5 seconds, while the dashboard is open and its browser tab is visible. A panel SHALL NOT start a reload while its previous one is running.

#### Scenario: Events table updates by itself
- **GIVEN** a table panel over `in:events` with a 5 second interval
- **WHEN** a matching event is stored while the dashboard is open
- **THEN** the event appears in the table without the viewer doing anything

#### Scenario: Hidden tab
- **WHEN** the browser tab is hidden
- **THEN** panels stop reloading
- **AND** they reload once when the tab is shown again

#### Scenario: Reload fails
- **WHEN** a reload returns an error
- **THEN** the panel keeps its last rows and shows that they could not be refreshed
