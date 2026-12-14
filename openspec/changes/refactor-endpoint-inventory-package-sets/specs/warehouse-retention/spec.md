## MODIFIED Requirements

### Requirement: Warehouse Retention Is A DB-Backed Operator Setting
Retention for every StarRocks warehouse dataset (flows, metrics, logs, events, mtr, otel, traces, bmp, attribution, endpoint_inventory) SHALL be stored as a deployment-scoped control-plane setting in CNPG, editable on an RBAC-gated Data retention settings page. Environment, Helm and Compose retention values SHALL seed a dataset's setting only when no stored setting exists. The attribution dataset SHALL default to 30 days, the endpoint_inventory dataset to 395 days, and every other dataset to 365 days.

#### Scenario: Seed default from Helm
- **GIVEN** Helm sets `analytics.starrocks.retentionDays.logs` to 180 and no stored setting exists for logs
- **WHEN** core starts
- **THEN** the logs retention setting is created with 180 days
- **AND** a later change on the settings page takes precedence over the Helm value

#### Scenario: Unset dataset uses the product default
- **GIVEN** no stored setting and no seed value for the metrics dataset
- **WHEN** core starts
- **THEN** the metrics retention setting is 365 days

#### Scenario: Endpoint inventory history uses its own default
- **GIVEN** no stored setting and no seed value for the endpoint_inventory dataset
- **WHEN** core starts
- **THEN** the endpoint_inventory retention setting is 395 days
