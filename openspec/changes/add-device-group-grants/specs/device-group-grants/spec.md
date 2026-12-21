## ADDED Requirements

### Requirement: Device Group Grant Resource
The system SHALL provide a `DeviceGroupGrant` resource linking one
`Identity.UserGroup` to one `Inventory.DeviceGroup` together with the set of
permission keys the grant confers. Grant permission keys MUST be validated
against the canonical RBAC permission catalog and MUST be scopable: one of
`devices.update`, `devices.cameras.view` and `devices.cameras.recordings.view`.
A given user group and device group pair MUST be unique.

#### Scenario: Admin grants a team write access to its devices
- **GIVEN** an authenticated admin
- **AND** a user group "Facilities Team" and a device group "Facilities Devices"
- **WHEN** the admin creates a grant linking them with permission `devices.update`
- **THEN** the grant SHALL persist
- **AND** members of "Facilities Team" SHALL be able to update devices whose `group_id`
  is "Facilities Devices"

#### Scenario: Grant with an unknown permission key is rejected
- **GIVEN** an authenticated admin
- **WHEN** they create a grant carrying the permission key `devices.frobnicate`
- **THEN** the request SHALL be rejected with a validation error
- **AND** no grant SHALL be persisted

#### Scenario: Grant with a non-scopable key is rejected
- **GIVEN** an authenticated admin
- **WHEN** they create a grant carrying `devices.delete`
- **THEN** the request SHALL be rejected with a validation error naming the key

#### Scenario: Only admins manage grants
- **GIVEN** an authenticated operator without `settings.rbac.manage`
- **WHEN** they attempt to create, update, or delete a device group grant
- **THEN** the request SHALL be rejected as forbidden

### Requirement: Scoped Device Write Authorization
An actor SHALL be authorized to update a device when it holds the fleet-wide
permission for that action, **or** when the device's `group_id` matches a device
group the actor has been granted that same permission on. Devices outside every
granted group MUST remain unwritable by a scoped actor. The scoped path SHALL
only widen access; no actor authorized before this change may lose access.

#### Scenario: Scoped user updates a device inside its grant
- **GIVEN** a user in "Facilities Team", holding no fleet-wide `devices.update`
- **AND** a grant of `devices.update` on device group "Facilities Devices"
- **WHEN** they update a device assigned to "Facilities Devices"
- **THEN** the update SHALL succeed

#### Scenario: Scoped user cannot update a device outside its grant
- **GIVEN** the same user and grant
- **WHEN** they update a device assigned to a different device group, or to no group
- **THEN** the request SHALL be rejected as forbidden

#### Scenario: A grant confers only the permissions it lists
- **GIVEN** a user whose only grant lists `devices.update`
- **WHEN** they attempt to delete a device inside that granted device group
- **THEN** the request SHALL be rejected as forbidden

#### Scenario: Existing fleet-wide operators are unaffected
- **GIVEN** a user holding fleet-wide `devices.update` and no grants
- **WHEN** they update any device, in any group or none
- **THEN** the update SHALL succeed exactly as before this change

### Requirement: Grant Revocation Takes Effect Immediately
The system SHALL invalidate the affected users' cached authorization context
when a grant is revoked, a user is removed from a granted user group, or a
granted device group is deleted, so the change applies on the user's next
request rather than after a cache TTL.

#### Scenario: Revoked grant stops authorizing writes
- **GIVEN** a scoped user who can currently update devices in a granted group
- **WHEN** an admin deletes that grant
- **THEN** the user's next update to a device in that group SHALL be rejected as
  forbidden

#### Scenario: Removing a user from the group revokes their scope
- **GIVEN** a scoped user authorized through their membership in "Facilities Team"
- **WHEN** an admin removes them from "Facilities Team"
- **THEN** their next update to a device in the granted group SHALL be rejected
  as forbidden

### Requirement: Scoped Users See Their Boundary
The device UI SHALL render write controls a scoped user is not authorized to use
as disabled rather than hidden, so that the boundary between readable and
writable devices is visible.

#### Scenario: Editing a device outside the grant
- **GIVEN** a scoped user viewing a device outside every granted device group
- **WHEN** the device detail page renders
- **THEN** edit controls SHALL be visible and disabled
- **AND** the reason SHALL be indicated to the user

### Requirement: Grants Cover Descendant Device Groups
A grant on a device group SHALL apply to that group and every descendant group.
Moving, re-parenting or deleting a device group MUST invalidate the cached
authorization context of every user holding a grant on it or on an ancestor.

#### Scenario: Grant on a region covers its sites
- **GIVEN** a grant of `devices.cameras.view` on device group "Region West"
- **AND** device group "Site 12" is a child of "Region West"
- **WHEN** a member of the granted user group opens a camera on a device in "Site 12"
- **THEN** access SHALL be granted

#### Scenario: Group moved out of the granted subtree
- **GIVEN** "Site 12" is moved under a different region
- **WHEN** the same member next requests that camera
- **THEN** access SHALL be refused

### Requirement: Device Group Management and Assignment
The system SHALL let users with `settings.rbac.manage` create, rename, move and
delete device groups in settings, and SHALL let users holding the fleet-wide
`devices.groups.assign` permission assign devices to a group from the device
list, the camera browser and CSV import.
`devices.groups.assign` MUST NOT be scopable, and the device `:update` action
MUST NOT accept `group_id`, so no scoped grant can change which group a device
belongs to.

#### Scenario: Bulk assignment from the device list
- **GIVEN** a user holding `devices.groups.assign`
- **WHEN** they select 40 devices and assign them to "Gate B12"
- **THEN** all 40 devices SHALL belong to "Gate B12"

#### Scenario: Scoped writer cannot change a device's group
- **GIVEN** a user whose only write access is a grant of `devices.update` on "Gate B12"
- **WHEN** they attempt to change a device's group
- **THEN** the request SHALL be rejected as forbidden

#### Scenario: Deleting a group that still has devices
- **WHEN** an admin deletes a device group that still has devices
- **THEN** the request SHALL be refused until the devices are moved
