## ADDED Requirements

### Requirement: Alerts are counted by time step
SRQL SHALL accept bare `time` as the only group of a `count()` on `in:alerts` with a time range, and SHALL return one row for each step of that range, oldest first, with the number of alerts raised in it.
SRQL SHALL take as step the smallest of 1m, 5m, 15m, 1h, 6h and 1d for which ceil((end - start) / step) is at most 90, and 1d when none is. Steps SHALL begin at UTC multiples of the step; the first and the last step MAY be cut by the range.
Each row SHALL carry `bucket`, the start of its step, the count under its alias, and `step`, the length of the step in seconds. A step without alerts SHALL be returned with the number 0.
Every alert of the range SHALL be counted in exactly one step, so the sum of all steps equals the number of alerts of the range. `limit:` SHALL have no effect on this form, the answer SHALL carry no `next_cursor` and no `prev_cursor`, and SRQL MUST NOT refuse it because of the number of steps.
This order replaces the order by count, which stays for all other groups of alerts.
SRQL SHALL refuse with an invalid-request error `time:<duration>` as a group of alerts, a time group without a time range, and a time group beside another group, and MUST NOT return alert rows in those cases.
Every filter SHALL apply to the counts exactly as it does to alert rows.

#### Scenario: Many alerts in one step
- **GIVEN** 600 alerts raised in one hour of the last 24
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time"`
- **THEN** the row of that hour has the number 600

#### Scenario: Quiet step
- **GIVEN** an hour in which no alert was raised, between two hours with alerts
- **WHEN** a client sends the same query
- **THEN** the row of that hour is present with the number 0

#### Scenario: Step for 24 hours
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time"`
- **THEN** every row has the step 3600 seconds, and there are 24 or 25 rows

#### Scenario: Step for 90 days
- **WHEN** a client sends `in:alerts time:last_90d stats:"count() as alerts by time"`
- **THEN** every row has the step 86400 seconds, and there are 90 or 91 rows

#### Scenario: Sum of all steps
- **GIVEN** 20,000 alerts raised in the last 3 days
- **WHEN** a client sends `in:alerts time:last_3d stats:"count() as alerts by time"`
- **THEN** the numbers of all rows add up to 20,000

#### Scenario: Alert on a boundary
- **GIVEN** one alert raised exactly at the start of an hour inside the last 24 hours
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time"`
- **THEN** that alert is counted in the row of the hour that starts there and in no other row

#### Scenario: Small limit
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time" limit:1`
- **THEN** SRQL returns all 24 or 25 rows
- **AND** the answer has no `next_cursor` and no `prev_cursor`

#### Scenario: Only critical alerts
- **WHEN** a client sends `in:alerts severity:critical time:last_24h stats:"count() as alerts by time"`
- **THEN** only critical alerts are counted

#### Scenario: Fixed step
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time:1h"`
- **THEN** SRQL returns an invalid-request error that names `by time`

#### Scenario: No time range
- **WHEN** a client sends `in:alerts stats:"count() as alerts by time"`
- **THEN** SRQL returns an invalid-request error

#### Scenario: Second group
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by severity,time"`
- **THEN** SRQL returns an invalid-request error
