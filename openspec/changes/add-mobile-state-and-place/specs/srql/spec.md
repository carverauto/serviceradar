## ADDED Requirements

### Requirement: Alerts sort by how severe they are
SRQL SHALL sort `in:alerts` by severity rank and not by the text of the severity, with `desc` meaning worst first: `emergency`, `critical`, `warning`, `info`, then any other value. `asc` SHALL give the reverse order.
A severity sort without a direction SHALL mean `desc`.
The same rank SHALL apply when severity is a later sort key.

#### Scenario: Emergency among many critical alerts
- **GIVEN** 100 open critical alerts and one open emergency alert
- **WHEN** a client sends `in:alerts status:(pending,escalated,acknowledged) sort:severity:desc,status:desc,triggered_at:desc limit:100`
- **THEN** the emergency alert is the first row

#### Scenario: No direction
- **WHEN** a client sends `in:alerts sort:severity`
- **THEN** emergency alerts come before critical, warning and info alerts

#### Scenario: Ascending order
- **WHEN** a client sends `in:alerts sort:severity:asc`
- **THEN** info alerts come before warning, critical and emergency alerts

### Requirement: Alerts sort by when they were resolved
SRQL SHALL sort `in:alerts` by `resolved_at` in both directions, with alerts that have no such time last.
SRQL SHALL break ties by descending alert ID for exactly `sort:resolved_at:desc,triggered_at:desc,id:desc`.

#### Scenario: Last resolved first
- **GIVEN** an alert raised 10 days ago and resolved now, and an alert raised and resolved one hour ago
- **WHEN** a client sends `in:alerts status:resolved sort:resolved_at:desc,triggered_at:desc,id:desc limit:100`
- **THEN** the alert raised 10 days ago is the first row

#### Scenario: Many alerts resolved in the same second
- **GIVEN** 150 alerts with the same `triggered_at` and the same `resolved_at`
- **WHEN** a client reads them with that sort in pages of 50
- **THEN** every alert is returned exactly once
