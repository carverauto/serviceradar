## ADDED Requirements

### Requirement: Storage Needed By Recorded Cameras

The product SHALL report how much archive space the recorded cameras need for their retention periods, including the space kept free above the overwrite threshold, and how many hours of video each recorder disk holds. It SHALL use measured rates where there is enough history and the stream's bitrate otherwise. It SHALL use the configured overwrite threshold when a space limit and an overwrite policy apply and assume 90% otherwise. For each bucket it SHALL add and separately report locked bytes once per object. These include held, quarantined or provider-blocked copies outside their streams' retention windows and verified archive receipts without a matching catalog entry, regardless of age. The figures SHALL be available in the settings, as metrics and to a control plane.

#### Scenario: Camera added
- **GIVEN** cameras that need 900 GB and an overwrite threshold of 90%
- **WHEN** a camera with a stream of 3 Mbps and 30 days of retention is set to record
- **THEN** the space needed SHALL rise by about 1,100 GB before the camera has any history

#### Scenario: Video that cannot be deleted
- **GIVEN** an overwrite threshold of 90% and cameras with 900 GB of video within their retention periods
- **WHEN** another 180 GB on hold is older than the retention periods
- **THEN** the space needed SHALL be 1,200 GB
- **AND** the 180 GB SHALL also be reported as a separate figure

#### Scenario: Verified receipt without a catalog entry
- **GIVEN** a bucket with 900 GB of video within retention and a 90% overwrite threshold
- **WHEN** verified receipts for another 180 GB in that bucket have no matching catalog entries
- **THEN** the bucket SHALL report 180 GB locked and 1,200 GB needed

#### Scenario: Unknown bitrate
- **WHEN** a recorded stream has neither history nor a known bitrate
- **THEN** it SHALL be listed as not included in the figure

#### Scenario: Kept without limit
- **WHEN** a stream is kept without limit
- **THEN** its bytes per day SHALL be reported apart from the space needed
