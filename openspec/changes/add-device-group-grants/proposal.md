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
- Replace the single-valued `Device.group_id` with a many-to-many
  `platform.device_group_memberships` join, so a device can belong to any
  number of device groups (location, function and team at once). A migration
  carries every existing `group_id` into a membership.
- Extend the actor's loaded RBAC context with the device group ids the actor
  holds a grant for, alongside the existing permission `MapSet`, reusing the
  existing two-tier cache and its invalidation hooks.
- Add a scoped authorization path to `Inventory.Device` policies: an actor may
  update a device if it holds the global permission **or** any of the
  device's groups (or an ancestor of one) is one it has been granted.
- Add admin UI and API for managing grants.
- A grant on a device group also covers every descendant group, so granting
  a region covers its sites without one grant per site.
- Grants may confer `devices.update`, `devices.cameras.view`,
  `devices.cameras.recordings.view` and `devices.cameras.ptz.control` (added by
  `add-camera-ptz-control`). Camera viewing is the one scoped read:
  `add-camera-walls-and-dashboard-catalog` applies it to every camera surface.
  Device inventory reads stay fleet-wide.
- Add the device group management the grants depend on, which has no UI
  today: a settings tree (create, rename, move, delete) and membership
  add/remove from the device list, the camera browser and CSV import. The
  existing `Device :assign_to_group` action evolves into membership add/remove
  behind a new `devices.groups.assign` permission, separate from general
  update, that a scoped grant cannot confer. A migration grants it to every
  built-in role and role profile that holds `devices.update` today.
- The scoped branch applies only to the ordinary `Device :update` action (and
  its Ash bulk execution, filtered to granted rows). `:soft_delete`,
  `:restore`, `:gateway_restore` and every other bulk action keep their
  existing fleet-wide checks.
- **Not breaking**: the global permission check is retained as the first
  `authorize_if`, and the assignment permission is granted to every role that
  can assign groups today, so every existing operator and admin keeps exactly
  the access they have today. The scoped path only ever *adds* access.

## Impact
- Affected specs: new `device-group-grants` (added), `ash-authorization`
  (added: device policies gain a resource-scoped branch).
- Affected systems: core authorization policies, RBAC actor loading and cache,
  database schema (grants and memberships tables; `Device.group_id` migrated
  into memberships and dropped), web-ng settings UI, admin API, device list and
  CSV import (membership add/remove), RBAC catalog (`devices.groups.assign`).
- Implemented as phase 2 of `add-camera-walls-and-dashboard-catalog`, whose
  camera policies consume the camera keys.
- Builds on `Inventory.DeviceGroup`, `Identity.UserGroup` and
  `Identity.UserGroupMembership`, which already exist. This change adds the
  membership join, the grant that links user groups to device groups, and the
  policy that reads it.
