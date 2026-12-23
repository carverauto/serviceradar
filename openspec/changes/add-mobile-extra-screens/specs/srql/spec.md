## ADDED Requirements

### Requirement: Alerts are counted by time bucket
SRQL SHALL accept `time:<duration>` as the only group of a `count()` on `in:alerts` with a time range, and SHALL return one row for each bucket of that range with the number of alerts that were raised in it, oldest bucket first.
A bucket without alerts SHALL be returned with the number 0.
This order replaces the order by count, which stays for all other groups of alerts.
When `limit:` is smaller than the number of buckets, the newest buckets SHALL be returned.
SRQL SHALL refuse with an invalid-request error a time group without a time range or beside another group, and MUST NOT return alert rows in that case.
Every filter SHALL apply to the counts exactly as it does to alert rows.

#### Scenario: Many alerts in one hour
- **GIVEN** 600 alerts raised in one hour of the last 24
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time:1h"`
- **THEN** the row of that hour has the number 600

#### Scenario: Quiet hour
- **GIVEN** an hour in which no alert was raised, between two hours with alerts
- **WHEN** a client sends the same query
- **THEN** the row of that hour is present with the number 0

#### Scenario: Only critical alerts
- **WHEN** a client sends `in:alerts severity:critical time:last_24h stats:"count() as alerts by time:1h"`
- **THEN** only critical alerts are counted

#### Scenario: No time range
- **WHEN** a client sends `in:alerts stats:"count() as alerts by time:1h"`
- **THEN** SRQL returns an invalid-request error

#### Scenario: Second group
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by severity,time:1h"`
- **THEN** SRQL returns an invalid-request error
