## ADDED Requirements

### Requirement: Integrity status in recording settings
The Recording & Storage view SHALL include a read-only Integrity tab, visible to users holding `settings.recording.view`, that reports whether receipt status is enabled in web-ng, the configured profile, the connector state and warnings, per-source progress, the last receipt time, the spool backlog, the contracted retention when reported, and a link to where Integrity is managed when the connector supplies one. The tab SHALL load no status and read no database data during disconnected mount.

#### Scenario: Receipt status not enabled in web-ng
- **GIVEN** receipt status is not enabled in web-ng
- **WHEN** a user with `settings.recording.view` opens the Integrity tab
- **THEN** the tab states that receipt status is not enabled in web-ng and links to the Integrity documentation
- **AND** it makes no claim about whether an Integrity connector is configured or running
- **AND** it issues no status lookup

#### Scenario: Healthy connector
- **GIVEN** the connector replies with state `ready`, every source `flowing` or `idle`, and a recent last receipt
- **WHEN** the tab renders
- **THEN** it shows the profile, the state, each source and the last receipt time
- **AND** a `test` profile is labeled as a test environment and never as secured

#### Scenario: Stalled source
- **GIVEN** the connector reports a source as `stalled` with an error class and a pending-since time, together with the `append_stalled` warning
- **WHEN** the tab renders
- **THEN** it marks that source as stalled, shows the error class and how long it has been stuck
- **AND** it does not present the connector as healthy, even when the connector state is `ready`

#### Scenario: Pairing pending
- **GIVEN** the connector state is `awaiting_pairing`
- **WHEN** the tab renders
- **THEN** it states that pairing is pending and shows the manage link when supplied
- **AND** it never displays a pairing code

### Requirement: Bounded Integrity status lookup
web-ng SHALL obtain Integrity status with one `integrity.connector.status.v1` request on the evidence capabilities subject, using a reply subject `integrity.replies.status.v1.<token>` whose token is 18 random bytes encoded as unpadded base64url. It SHALL issue at most one request per 30 seconds from any trigger, including the visible refresh and a Refresh action, which stays disabled until 30 seconds after the previous request; it SHALL discard replies to superseded requests, and accept a reply only when it is at most 8192 bytes, parses, and echoes the request schema, the configured profile and the lowercase SHA-256 of the exact request bytes.

#### Scenario: Invalid or missing reply
- **WHEN** no reply arrives in time, or the reply mismatches the schema, profile or request digest, exceeds 8192 bytes or fails to parse
- **THEN** the tab shows "Status unavailable" and makes no positive health claim

#### Scenario: Refresh within the bound
- **WHEN** a user tries to refresh less than 30 seconds after the previous request
- **THEN** no request is issued and the tab shows when the next check is allowed

#### Scenario: Closed enumerations only
- **WHEN** a reply carries a warning outside `alarm_path_missing`, `recovery_key_missing`, `recovery_wrap_missing`, `anchoring_degraded`, `append_stalled`, or an error class outside `profile_not_enabled`, `not_enrolled`, `revoked`, `quarantined`, `spool_full`, `transport`, `unanswered`, `protocol`, `key_backend`, `invalid_source_event`, `other`
- **THEN** the tab renders it as "other" and never renders free text from the reply

#### Scenario: Untrusted manage link
- **WHEN** the reply's `manage_url` is absent or not an `https` URL
- **THEN** the tab shows no manage link

### Requirement: Integrity settings stay out of web-ng
The Integrity tab SHALL NOT accept, store or display an Integrity API key, a pairing code, signing or Transit keys, retention choices, or hosted storage settings. Those SHALL be managed where the subscription is managed, reached through the manage link.

#### Scenario: No credential surfaces
- **WHEN** any user opens the Integrity tab
- **THEN** it contains no input for an API key, pairing code, key material, retention or bucket configuration
