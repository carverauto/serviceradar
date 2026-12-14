## ADDED Requirements

### Requirement: Space limit for the warehouse
The system SHALL support an optional space limit for the telemetry warehouse. It SHALL keep, for each dataset, the smaller of its retention setting and the number of most recent days whose data fits into 90% of the limit together. The retention settings SHALL NOT be changed by it. Without a limit, retention SHALL work by days alone.

#### Scenario: Oldest data first across datasets
- **GIVEN** a limit into which 120 days fit, flows and logs set to 365 days and process attribution set to 30 days
- **WHEN** the limit is applied
- **THEN** flows and logs SHALL keep 120 days and process attribution SHALL keep 30 days

#### Scenario: Everything fits
- **GIVEN** a limit into which all wanted days fit
- **WHEN** the limit is applied
- **THEN** every dataset SHALL keep its retention setting

#### Scenario: Limit raised
- **GIVEN** datasets that keep 120 days because of the limit, with a setting of 365 days
- **WHEN** the limit is raised so that 200 days fit
- **THEN** data SHALL be kept until it is 200 days old, and data that was already deleted SHALL stay deleted

#### Scenario: No limit
- **GIVEN** an installation without a limit
- **WHEN** telemetry grows
- **THEN** nothing SHALL be deleted before its retention setting

### Requirement: The limit deletes only on reliable figures
The system SHALL NOT delete telemetry for space when the size of any part of the warehouse is unknown. It SHALL keep at least 7 days of each dataset, or its retention setting if that is shorter. A calculation that would delete more than half of the stored telemetry SHALL be applied only when the next calculation agrees.

#### Scenario: Size missing
- **WHEN** the warehouse does not return the size of a table
- **THEN** the number of days kept SHALL stay as it was
- **AND** after an hour an event SHALL report that the limit cannot be checked

#### Scenario: Limit far too small
- **GIVEN** a limit into which 3 days fit
- **WHEN** the limit is applied
- **THEN** 7 days SHALL be kept and an event SHALL report that the limit is exceeded

#### Scenario: One wrong reading
- **WHEN** one calculation says that 10 days fit instead of 120 and the next says 120 again
- **THEN** nothing SHALL be deleted because of the first

### Requirement: Telemetry is accepted when the limit is reached
The system SHALL keep storing new telemetry when the warehouse is at or above its limit.

#### Scenario: Above the limit
- **GIVEN** a warehouse above its limit
- **WHEN** new telemetry arrives
- **THEN** it SHALL be stored and the oldest days SHALL be deleted

### Requirement: Setting the limit
Users with `settings.data_retention.manage` SHALL be able to set, change and remove the limit on the data retention page. The page SHALL show how many days fit and which data would be deleted, and SHALL ask for confirmation when data would be deleted. An applied storage entitlement with an enabled warehouse part SHALL set the limit, and the page SHALL then show it read-only.

#### Scenario: Limit that deletes data
- **GIVEN** a warehouse that stores 400 GB
- **WHEN** a user enters a limit of 200 GB
- **THEN** the page SHALL show the oldest day that would be kept and SHALL save only after confirmation

#### Scenario: Managed installation
- **WHEN** a storage entitlement with a warehouse allocation is applied
- **THEN** that allocation SHALL be the limit and the field SHALL NOT be editable

#### Scenario: Policy that stops storing
- **WHEN** an entitlement has an enabled warehouse part with the policy `stop_archiving`
- **THEN** the entitlement SHALL be refused and the previous one SHALL stay in force

#### Scenario: Sender checks support
- **WHEN** a sender reads the capabilities of the private storage API
- **THEN** they SHALL say whether the installation applies a warehouse limit

### Requirement: Warehouse space is visible
The data retention page, the metrics and the storage usage report SHALL show the limit, the space used, growth per day, days kept, days that fit and the space the wanted retention needs. An unknown figure SHALL be shown as unknown and not as 0. The system SHALL emit an event when fewer days fit than wanted, when that ends, and when deletion for space begins.

#### Scenario: Fewer days fit
- **GIVEN** a retention setting of 365 days and a limit into which 120 days fit
- **WHEN** a user opens the data retention page
- **THEN** it SHALL show both numbers and the space that 365 days would need

#### Scenario: New installation
- **GIVEN** a warehouse with 2 days of telemetry
- **WHEN** the figures are read
- **THEN** growth per day and the space needed SHALL be unknown
