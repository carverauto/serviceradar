## ADDED Requirements

### Requirement: Devices Belong To Many Device Groups
The system SHALL record device group membership in a many-to-many join, so a
device can belong to any number of device groups, replacing the single-valued
`Device.group_id`. A migration MUST carry every existing non-null `group_id`
into a membership before the column is dropped.

#### Scenario: Camera in a location group and a function group
- **GIVEN** a device in device group "Gate B12"
- **WHEN** a user holding `devices.groups.assign` adds it to "Entrance cameras"
- **THEN** the device SHALL belong to both groups

#### Scenario: Existing assignments survive the migration
- **GIVEN** devices assigned through `group_id` before this change
- **WHEN** the migration runs
- **THEN** each device SHALL be a member of exactly the group it was assigned to

### Requirement: Device Group Grant Resource
The system SHALL provide a `DeviceGroupGrant` resource linking one
`Identity.UserGroup` to one `Inventory.DeviceGroup` together with the set of
permission keys the grant confers. Grant permission keys MUST be validated
against the canonical RBAC permission catalog and MUST be scopable: one of
`devices.update`, `devices.cameras.view`, `devices.cameras.recordings.view` and
`devices.cameras.ptz.control`.
A given user group and device group pair MUST be unique.

#### Scenario: Admin grants a team write access to its devices
- **GIVEN** an authenticated admin
- **AND** a user group "Facilities Team" and a device group "Facilities Devices"
- **WHEN** the admin creates a grant linking them with permission `devices.update`
- **THEN** the grant SHALL persist
- **AND** members of "Facilities Team" SHALL be able to update devices that are
  members of "Facilities Devices"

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
An actor SHALL be authorized to run the ordinary device `:update` action when it
holds the fleet-wide `devices.update` permission, **or** when any device group
the device belongs to, or an ancestor of one, has been granted to the actor with
`devices.update`. A bulk execution of `:update` SHALL touch only the granted
rows. The grant SHALL NOT authorize any other action, including `:soft_delete`,
`:restore`, `:gateway_restore`, `:assign_to_group` and their bulk forms. Devices
outside every granted group MUST remain unwritable by a scoped actor. The scoped path SHALL
only widen access; no actor authorized before this change may lose access.

#### Scenario: Scoped user updates a device inside its grant
- **GIVEN** a user in "Facilities Team", holding no fleet-wide `devices.update`
- **AND** a grant of `devices.update` on device group "Facilities Devices"
- **WHEN** they update a device that is a member of "Facilities Devices", even
  if it is also a member of an ungranted group
- **THEN** the update SHALL succeed

#### Scenario: Scoped user cannot update a device outside its grant
- **GIVEN** the same user and grant
- **WHEN** they update a device that belongs only to other device groups, or to no group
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
Creating, moving, re-parenting or deleting a device group MUST invalidate the
cached authorization context of every user holding a grant on it or on an
ancestor, including the ancestors under both the old and the new parent of a
move.

#### Scenario: Grant on a region covers its sites
- **GIVEN** a grant of `devices.cameras.view` on device group "Region West"
- **AND** device group "Site 12" is a child of "Region West"
- **WHEN** a member of the granted user group opens a camera on a device in "Site 12"
- **THEN** access SHALL be granted

#### Scenario: New child group under a cached grant
- **GIVEN** a member whose context with a grant on "Region West" is cached
- **WHEN** device group "Site 13" is created under "Region West" and a camera's device is added to it
- **THEN** the member's next request for that camera SHALL be granted

#### Scenario: Group moved out of the granted subtree
- **GIVEN** "Site 12" is moved under a different region
- **WHEN** the same member next requests that camera
- **THEN** access SHALL be refused

### Requirement: Device Group Management and Assignment
The system SHALL let users with `settings.rbac.manage` create, rename, move and
delete device groups in settings, and SHALL let users holding the fleet-wide
`devices.groups.assign` permission add devices to and remove them from groups
from the device list, the camera browser and CSV import, through the existing
`:assign_to_group` action evolved into membership add/remove.
`devices.groups.assign` MUST NOT be scopable, `:assign_to_group` MUST be
authorized by it rather than by the general update policy, and the device
`:update` action MUST NOT accept membership changes, so no scoped grant can
change which groups a device belongs to.
A migration MUST grant `devices.groups.assign` to every built-in role and role
profile that holds `devices.update` when it runs, so no existing operator loses
the ability to assign groups.

#### Scenario: Bulk assignment from the device list
- **GIVEN** a user holding `devices.groups.assign`
- **WHEN** they select 40 devices and add them to "Gate B12"
- **THEN** all 40 devices SHALL belong to "Gate B12" in addition to their other groups

#### Scenario: Existing operators keep group assignment
- **GIVEN** a role profile holding `devices.update` before this change
- **WHEN** the migration runs
- **THEN** the profile SHALL also hold `devices.groups.assign`

#### Scenario: Scoped writer cannot change a device's group
- **GIVEN** a user whose only write access is a grant of `devices.update` on "Gate B12"
- **WHEN** they attempt to add a device to or remove it from a group
- **THEN** the request SHALL be rejected as forbidden

#### Scenario: Deleting a group that still has devices
- **WHEN** an admin deletes a device group that still has members
- **THEN** the request SHALL be refused until the members are removed
