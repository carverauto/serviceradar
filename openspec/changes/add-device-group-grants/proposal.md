# Change: Scope device write access to device groups

## Why
- RBAC permissions are a flat set of keys with no resource dimension:
  `RBAC.has_permission?/3` takes a permission string and no resource, and no
  call site passes one. `devices.update` therefore means **every device or
  none**.
- A team responsible for a subset of devices needs write access to those devices.
- Today the only way to let that team retag or update its own devices is to
  grant `devices.update` fleet-wide, which also lets them edit every other
  device in inventory.

## What Changes
- Add `ServiceRadar.Identity.DeviceGroupGrant`: a join between an existing
  `Identity.UserGroup` and an existing `Inventory.DeviceGroup`, carrying the
  permission keys the grant confers.
- Extend the actor's loaded RBAC context with the device group ids the actor
  holds a grant for, alongside the existing permission `MapSet`, reusing the
  existing two-tier cache and its invalidation hooks.
- Add a scoped authorization path to `Inventory.Device` policies: an actor may
  update a device if it holds the global permission **or** the device's
  `group_id` is one it has been granted.
- Add admin UI and API for managing grants.
- A grant on a device group also covers every descendant group, so granting
  a region covers its sites without one grant per site.
- Grants may confer `devices.update`, `devices.cameras.view` and
  `devices.cameras.recordings.view`. Camera viewing is the one scoped read:
  `add-camera-walls-and-dashboard-catalog` applies it to every camera surface.
  Device inventory reads stay fleet-wide.
- Add the device group management the grants depend on, which has no UI
  today: a settings tree (create, rename, move, delete) and assignment from the
  device list, the camera browser and CSV import, behind a new
  `devices.groups.assign` permission that a scoped grant cannot confer.
- **Not breaking**: the global permission check is retained as the first
  `authorize_if`, so every existing operator and admin keeps exactly the access
  they have today. The scoped path only ever *adds* access.

## Impact
- Affected specs: new `device-group-grants` (added), `ash-authorization`
  (modified — device policies gain a resource-scoped branch).
- Affected systems: core authorization policies, RBAC actor loading and cache,
  database schema (one new table), web-ng settings UI, admin API, device list
  and CSV import (group assignment), RBAC catalog (`devices.groups.assign`).
- Implemented as phase 2 of `add-camera-walls-and-dashboard-catalog`, whose
  camera policies consume the camera keys.
- Depends on nothing new: `Inventory.DeviceGroup` (with `has_many :devices` via
  `Device.group_id`), `Identity.UserGroup`, and `Identity.UserGroupMembership`
  all already exist. This change adds only the grant that links them and the
  policy that reads it.
