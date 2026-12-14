## ADDED Requirements

### Requirement: Space limit for the warehouse
The system SHALL support an optional space limit for the telemetry warehouse. It SHALL keep, for each dataset, the smaller of its retention setting and the days that fit, which is one number for all datasets. The retention settings SHALL NOT be changed by it. Without a limit, retention SHALL work by days alone.

The size of N days SHALL be the bytes of tables that cannot be deleted for space plus, for each dataset, the bytes of its newest days, as many as the smaller of N and its retention setting. A stored day SHALL count with its stored size. A day before the oldest stored day of the dataset SHALL count with the growth per day of the dataset, which is the average size of its last 7 full days. A dataset without data SHALL count as 0.

The days that fit SHALL be the largest N, from 7 to the longest retention setting, whose size is at most 90% of the limit, and 7 when there is none. The space needed SHALL be the size of the longest retention setting divided by 0.9.

The growth per day of a dataset with fewer than 7 full days of data is unknown. While a day that is not stored needs it, the days that fit and the space needed SHALL be unknown, and deletion SHALL use stored sizes only.

#### Scenario: Oldest data first across datasets
- **GIVEN** a limit into which 120 days fit, flows and logs set to 365 days and process attribution set to 30 days
- **WHEN** the limit is applied
- **THEN** flows and logs SHALL keep 120 days and process attribution SHALL keep 30 days

#### Scenario: Everything fits
- **GIVEN** a warehouse that stores 20 days in 40 GB and grows by 2 GB per day, a limit of 1000 GB and a setting of 365 days for every dataset
- **WHEN** the limit is applied
- **THEN** the days that fit SHALL be 365 and not the 20 stored days
- **AND** every dataset SHALL keep its retention setting

#### Scenario: Dataset with a shorter setting
- **GIVEN** flows set to 365 days with 100 days stored at 1 GB per day, and process attribution set to 30 days with 30 days stored at 4 GB per day
- **WHEN** a limit of 600 GB is applied
- **THEN** the space needed SHALL be about 539 GB and every dataset SHALL keep its retention setting

#### Scenario: Limit raised
- **GIVEN** datasets that keep 120 days because of the limit, with a setting of 365 days
- **WHEN** the limit is raised so that 200 days fit
- **THEN** the days that fit SHALL be 200 while 120 days are stored
- **AND** data SHALL be kept until it is 200 days old, and data that was already deleted SHALL stay deleted

#### Scenario: No limit
- **GIVEN** an installation without a limit
- **WHEN** telemetry grows
- **THEN** nothing SHALL be deleted before its retention setting

### Requirement: The limit deletes only on reliable figures
The system SHALL NOT delete telemetry for space when the size of any part of the warehouse is unknown. It SHALL keep at least 7 days of each dataset, or its retention setting if that is shorter.

#### Scenario: Size missing
- **WHEN** the warehouse does not return the size of a table
- **THEN** the number of days kept SHALL stay as it was
- **AND** after an hour an event SHALL report that the limit cannot be checked

#### Scenario: Limit far too small
- **GIVEN** a warehouse that stores 30 days and a limit with room for only the last 3
- **WHEN** the limit is applied
- **THEN** 7 days SHALL be kept and an event SHALL report that the limit is exceeded

### Requirement: Telemetry is accepted when the limit is reached
The system SHALL keep storing new telemetry when the warehouse is at or above its limit.

#### Scenario: Above the limit
- **GIVEN** a warehouse that stores 30 days and is above its limit
- **WHEN** new telemetry arrives
- **THEN** it SHALL be stored and the oldest days SHALL be deleted

### Requirement: Setting the limit
Users with `settings.data_retention.manage` SHALL be able to set, change and remove the limit on the data retention page. The page SHALL show how many days fit and which data would be deleted, and SHALL ask for confirmation when data would be deleted. An applied storage entitlement with an enabled warehouse part SHALL set the limit, and the page SHALL then show it read-only. The limit SHALL be the allocation or, with metered overage, its `cap_bytes`. A pending change SHALL apply at its `effective_at` and `retention.max_days` SHALL cap the retention settings, both with the same rules as for recordings.

#### Scenario: Limit that deletes data
- **GIVEN** a warehouse that stores 400 GB
- **WHEN** a user enters a limit of 200 GB
- **THEN** the page SHALL show the oldest day that would be kept and SHALL save only after confirmation

#### Scenario: Managed installation
- **WHEN** a storage entitlement with a warehouse allocation and overage off is applied
- **THEN** that allocation SHALL be the limit and the field SHALL NOT be editable

#### Scenario: Policy that stops storing
- **WHEN** an entitlement has an enabled warehouse part with the policy `stop_archiving`
- **THEN** the entitlement SHALL be refused and the previous one SHALL stay in force

#### Scenario: Metered overage
- **WHEN** the warehouse part has an allocation of 400 GB and metered overage with a cap of 600 GB
- **THEN** the limit SHALL be 600 GB

#### Scenario: Pending change
- **GIVEN** a warehouse allocation of 400 GB, overage off, and a pending allocation of 300 GB
- **WHEN** its `effective_at` is reached
- **THEN** the limit SHALL change from 400 GB to 300 GB, and not before

#### Scenario: Maximum days
- **GIVEN** a retention setting of 400 days
- **WHEN** an entitlement with a warehouse `retention.max_days` of 365 is applied
- **THEN** at most 365 days SHALL be kept and the stored setting SHALL stay 400

### Requirement: Warehouse space is visible
The data retention page, the metrics and the storage usage report SHALL show the limit, the space used, growth per day, days kept, days that fit and the space the wanted retention needs. An unknown figure SHALL be shown as unknown and not as 0. The system SHALL store the figures once per UTC day, as the last reading of that day, and the storage usage report SHALL read them from there. The system SHALL emit an event when fewer days fit than wanted, when that ends, and when deletion for space begins.

#### Scenario: Fewer days fit
- **GIVEN** a retention setting of 365 days and a limit into which 120 days fit
- **WHEN** a user opens the data retention page
- **THEN** it SHALL show both numbers and the space that 365 days would need

#### Scenario: New installation
- **GIVEN** a warehouse with 2 days of telemetry and settings of 365 days
- **WHEN** the figures are read
- **THEN** growth per day, the days that fit and the space needed SHALL be unknown

#### Scenario: Dataset without data
- **GIVEN** one dataset without data and all others with at least 7 full days
- **WHEN** the figures are calculated
- **THEN** the empty dataset SHALL count as 0, and the days that fit and the space needed SHALL be known

#### Scenario: Day without a reading
- **GIVEN** a past day for which no figures were stored
- **WHEN** the storage usage report is read for that day
- **THEN** its warehouse figures SHALL be unknown and SHALL NOT be filled from today's figures
