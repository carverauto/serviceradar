## ADDED Requirements

### Requirement: Private authored dashboards are open only to the owner and the administrative bypass

The system SHALL let only the owner, and holders of `analytics.dashboards.view_all`, open a private authored dashboard or its panels. A user or group access grant on a private authored dashboard MUST NOT give view, edit, listing, search or export access. Changing a private dashboard or its panels SHALL require being the owner, or holding both `analytics.dashboards.edit` and `analytics.dashboards.view_all`. Archiving or deleting it SHALL require `analytics.dashboards.delete` together with being the owner or holding `analytics.dashboards.view_all`. The system SHALL keep grants on a private dashboard, and they SHALL apply again when the dashboard is no longer private.

#### Scenario: Making a dashboard private withdraws granted access
- **GIVEN** a shared dashboard that a user can edit and a group can view through grants
- **WHEN** the owner changes it to private
- **THEN** the user and the group's members SHALL NOT be able to open, list, search, edit or export it or its panels
- **AND** the owner and holders of `analytics.dashboards.view_all` SHALL still be able to open it
- **AND** the grants SHALL remain stored

#### Scenario: The edit permission alone does not reach a private dashboard
- **GIVEN** a private dashboard and a user who is not its owner and holds `analytics.dashboards.edit` but not `analytics.dashboards.view_all`
- **WHEN** the user tries to change or restore the dashboard, or add, change or remove one of its panels
- **THEN** the system SHALL refuse
- **AND** it SHALL allow the same changes once the dashboard is shared

#### Scenario: The delete permission alone does not reach a private dashboard
- **GIVEN** a private dashboard and a user who is not its owner and holds `analytics.dashboards.delete` but not `analytics.dashboards.view_all`
- **WHEN** the user tries to archive or delete the dashboard
- **THEN** the system SHALL refuse
- **AND** it SHALL allow the same action once the dashboard is shared

#### Scenario: Sharing again restores granted access
- **GIVEN** a private dashboard with stored grants
- **WHEN** the owner changes it to shared
- **THEN** each grant SHALL give the access it gave before the dashboard was private

#### Scenario: A private homepage is reported as an audience gap
- **GIVEN** a private dashboard with a view grant for a group
- **WHEN** an administrator sets it as that group's homepage
- **THEN** the interface SHALL warn that the group's members cannot all open it

### Requirement: Adding a grant to a private authored dashboard shares it

The system SHALL change a private authored dashboard to shared in the same transaction that adds a user or group access grant to it, whichever interface adds the grant. The audit event for the grant SHALL record that the visibility changed. Revoking a grant SHALL NOT change visibility.

#### Scenario: A grant shares the dashboard
- **GIVEN** a private authored dashboard
- **WHEN** an authorized user grants a user or a group access to it
- **THEN** the grant and the shared visibility SHALL commit together
- **AND** the audit event SHALL record the visibility change

#### Scenario: A failed grant leaves the dashboard private
- **GIVEN** a private authored dashboard
- **WHEN** adding a grant to it fails or is not authorized
- **THEN** the dashboard SHALL still be private

#### Scenario: Revoking the last grant
- **GIVEN** a dashboard that became shared when a grant was added
- **WHEN** the last grant is revoked
- **THEN** the dashboard SHALL stay shared

### Requirement: The interface explains what Private does to existing grants

When a user chooses Private for an authored dashboard that has access grants, the interface SHALL say, before the change is saved, that the people and groups it is shared with lose access until it is shared again. While the dashboard is private, its sharing settings and the policy editor SHALL say that its grants give no access.

#### Scenario: Choosing Private on a dashboard with grants
- **GIVEN** a shared dashboard with at least one grant
- **WHEN** the owner selects Private in its sharing settings
- **THEN** the settings SHALL show the warning before the owner saves

### Requirement: Upgrading keeps granted access to private dashboards

The upgrade that introduces this rule SHALL change every private authored dashboard that has at least one access grant to shared, and SHALL record the change in the dashboard's history. It SHALL leave private dashboards without grants private.

#### Scenario: Private dashboards at upgrade
- **GIVEN** one private dashboard with a grant and one without
- **WHEN** the upgrade runs
- **THEN** the dashboard with a grant SHALL be shared
- **AND** the dashboard without a grant SHALL stay private
