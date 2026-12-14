## ADDED Requirements

### Requirement: Space limit for the warehouse
The system SHALL support an optional space limit for the telemetry warehouse. The kept days of a dataset for a number N SHALL be the smaller of N and its retention setting, but at least 2 for process attribution and at least 1 for every other dataset. Each dataset SHALL keep its kept days for the days to keep, which is one number for all datasets. The retention settings SHALL NOT be changed by it. Without a limit, retention SHALL work by days alone.

Days SHALL be UTC calendar days, counted back from today. The lower bound is the smaller of 7 and the longest retention setting. The days to keep SHALL be the largest N, from the lower bound to the longest setting, for which the bytes of tables that cannot be deleted for space plus, for each dataset, its stored days among its kept days for N are at most 90% of the limit. They SHALL be the lower bound when not even that fits. Only stored sizes SHALL be used.

While all stored bytes together are above 90% of the limit, the system SHALL drop the daily partitions of each dataset that are older than its kept days. It SHALL NOT drop any other partition for space.

#### Scenario: Oldest data first across datasets
- **GIVEN** stored data of which the newest 120 days fit, flows and logs set to 365 days and process attribution set to 30 days
- **WHEN** the limit is applied
- **THEN** flows and logs SHALL keep 120 days and process attribution SHALL keep 30 days

#### Scenario: Everything stored fits
- **GIVEN** a warehouse that stores 20 days in 40 GB, a limit of 100 GB and a setting of 365 days for every dataset
- **WHEN** the limit is applied and a new day begins
- **THEN** nothing SHALL be deleted, although fewer than 365 days will fit

#### Scenario: Dataset with days without data
- **GIVEN** days to keep of 40 and a dataset set to 365 days that has data only from 10 and from 50 days ago
- **WHEN** the limit is applied
- **THEN** the data from 50 days ago SHALL be deleted and the data from 10 days ago SHALL be kept
- **AND** data that arrives for a new day SHALL NOT cause the data from 10 days ago to be deleted

#### Scenario: Data older than the setting
- **GIVEN** one dataset with 300 days stored at 1 GB per day, no other data, a limit of 100 GB and a setting that was just lowered to 30 days
- **WHEN** the limit is applied
- **THEN** the days to keep SHALL be 30 and only data older than 30 days SHALL be deleted
- **AND** no event SHALL say that fewer days fit than wanted

#### Scenario: Process attribution set to 1 day
- **GIVEN** process attribution set to 1 day and stored data above 90% of the limit
- **WHEN** the limit is applied
- **THEN** process attribution from today and yesterday SHALL be kept

#### Scenario: All settings shorter than 7 days
- **GIVEN** a setting of 5 days for every dataset and stored data that fits
- **WHEN** the limit is applied
- **THEN** the days to keep SHALL be 5

#### Scenario: Limit raised
- **GIVEN** a warehouse that stores 120 days because of the limit, with a setting of 365 days
- **WHEN** the limit is raised so that 200 days fit
- **THEN** nothing SHALL be deleted while the stored data is at most 90% of the new limit
- **AND** data that was already deleted SHALL stay deleted

#### Scenario: No limit
- **GIVEN** an installation without a limit
- **WHEN** telemetry grows
- **THEN** nothing SHALL be deleted before its retention setting

### Requirement: The limit deletes only on reliable figures
The system SHALL NOT delete telemetry for space when the size of any part of the warehouse is unknown. It SHALL keep at least 7 days of each dataset, or its retention setting if that is shorter, and at least 2 days of process attribution.

#### Scenario: Size missing
- **WHEN** the warehouse does not return the size of a table
- **THEN** nothing SHALL be deleted for space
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
Users with `settings.data_retention.manage` SHALL be able to set, change and remove the limit on the data retention page. Before saving, the page SHALL show the days to keep and which data would be deleted, and SHALL ask for confirmation when data would be deleted. An applied storage entitlement with an enabled warehouse part SHALL set the limit, and the page SHALL then show it read-only. The limit SHALL be the allocation or, with metered overage, its `cap_bytes`. A pending change SHALL apply at its `effective_at` and `retention.max_days` SHALL cap the retention settings, both with the same rules as for recordings.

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
- **THEN** at most 365 days SHALL be kept, also when everything fits, and the stored setting SHALL stay 400

### Requirement: Warehouse space is visible
The data retention page, the metrics and the storage usage report SHALL show the limit, the space used, daily growth, days stored, days that fit and the space needed for the wanted retention. An unknown figure SHALL be shown as unknown and not as 0. The system SHALL store the figures once per UTC day, as the last reading of that day, and the storage usage report SHALL read them from there. The system SHALL emit an event when the days that fit or the days to keep fall below a retention setting, when that ends, and at the first deletion for space in between.

Daily growth, days that fit and space needed are a forecast and SHALL NOT delete anything. Daily growth SHALL be the bytes of a dataset in the last 7 full days divided by 7, with days without data as 0. When its oldest stored day is more recent, only the full days since then SHALL count. Without a full day of data it SHALL be 0. The days that fit SHALL be the largest N, from 0 to the longest retention setting, for which the sum used for the days to keep is at most 90% of the limit, and 0 when there is none. Here the sum also includes, for each dataset, its daily growth for each of its kept days for N that is before its oldest stored day. The space needed SHALL be the same sum for the longest retention setting, divided by 0.9. Only a warehouse without one full day SHALL have no forecast.

#### Scenario: Fewer days fit
- **GIVEN** a retention setting of 365 days and a limit into which 120 days fit
- **WHEN** a user opens the data retention page
- **THEN** it SHALL show both numbers and the space that 365 days would need

#### Scenario: More days fit than are stored
- **GIVEN** a warehouse that stores 120 days with a setting of 365 days
- **WHEN** 90% of the limit has room for 80 more days at the daily growth
- **THEN** the days that fit SHALL be 200

#### Scenario: Fewer than 7 days fit
- **GIVEN** a setting of 7 days for every dataset, 2 full days stored at 50 GB per day, no other data and a limit of 200 GB
- **WHEN** the figures are read
- **THEN** the days that fit SHALL be below 7 and the event that fewer days fit than wanted SHALL be sent
- **AND** nothing SHALL be deleted

#### Scenario: Dataset with a shorter setting
- **GIVEN** flows set to 365 days with 100 days stored at 1 GB per day, process attribution set to 30 days with 30 days stored at 4 GB per day, no other data and a limit of 600 GB
- **WHEN** the figures are read
- **THEN** the space needed SHALL be about 539 GB and the days that fit SHALL be 365

#### Scenario: New installation
- **GIVEN** a warehouse whose first telemetry arrived today
- **WHEN** the figures are read
- **THEN** daily growth, the days that fit and the space needed SHALL be unknown

#### Scenario: New or empty dataset
- **GIVEN** a warehouse with 100 days of telemetry, one dataset with data only from today and one without data
- **WHEN** the figures are read
- **THEN** the daily growth of both SHALL be 0, and the days that fit and the space needed SHALL be known

#### Scenario: Day without a reading
- **GIVEN** a past day for which no figures were stored
- **WHEN** the storage usage report is read for that day
- **THEN** its warehouse figures SHALL be unknown and SHALL NOT be filled from today's figures
