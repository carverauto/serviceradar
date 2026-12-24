## ADDED Requirements

### Requirement: Alerts are counted by time bucket
SRQL SHALL accept `time` or `time:<duration>` as the only group of a `count()` on `in:alerts` with a time range, and SHALL return one row for each step of that range with the number of alerts that were raised in it.
A step without alerts SHALL be returned with the number 0, and every alert of the range SHALL be counted in exactly one step.
With `time` without a duration, SRQL SHALL take the smallest of 1m, 5m, 15m, 1h, 6h and 1d that gives at most 90 steps, and every row SHALL name its step.
With `time:<duration>`, SRQL SHALL use exactly that step and MUST NOT refuse it for the number of steps.
SRQL SHALL return the steps in pages of consecutive steps, the newest page first and the oldest step first within a page, with a `next_cursor` to the earlier steps while any remain. The cursor SHALL fix the end of the range of the first page.
SRQL SHALL read only the alerts of the page and build only its steps. When `limit:` asks for more steps than the server builds in one page, SRQL SHALL return a smaller page with a `next_cursor`, MUST NOT return an error, and MUST NOT leave out a step.
This order replaces the order by count, which stays for all other groups of alerts.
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

#### Scenario: Automatic step
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time"`
- **THEN** SRQL returns 24 or 25 rows with the step 1h, each naming that step
- **AND** the same query with `time:last_7d` uses the step 6h

#### Scenario: Fine step over a long range
- **GIVEN** alerts raised across the last 24 hours
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time:1s" limit:1000` and follows `next_cursor` until there is none
- **THEN** every second of the 24 hours comes exactly once over all pages, with 0 where no alert was raised
- **AND** no request returns an error

#### Scenario: Large limit
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by time:1s" limit:10000000`
- **THEN** SRQL returns a page of the newest steps that is smaller than the limit, with a `next_cursor`, and no error

#### Scenario: Sum of all steps
- **GIVEN** 20,000 alerts raised in the last 3 days
- **WHEN** a client sends `in:alerts time:last_3d stats:"count() as alerts by time:1m"` and follows `next_cursor` until there is none
- **THEN** the numbers of all steps add up to 20,000

#### Scenario: Only critical alerts
- **WHEN** a client sends `in:alerts severity:critical time:last_24h stats:"count() as alerts by time:1h"`
- **THEN** only critical alerts are counted

#### Scenario: No time range
- **WHEN** a client sends `in:alerts stats:"count() as alerts by time:1h"`
- **THEN** SRQL returns an invalid-request error

#### Scenario: Second group
- **WHEN** a client sends `in:alerts time:last_24h stats:"count() as alerts by severity,time:1h"`
- **THEN** SRQL returns an invalid-request error
