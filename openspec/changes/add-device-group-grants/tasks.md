## 1. Data model
- [x] 1.1 Add `ServiceRadar.Identity.DeviceGroupGrant` (user_group_id, device_group_id, permissions, metadata) with a unique identity on (user_group_id, device_group_id).
- [x] 1.2 Validate grant permission keys against the RBAC catalog, reusing `Identity.Validations.PermissionKeys`.
- [x] 1.3 Add the migration for the grants table with FKs to user groups and device groups, both `on_delete: :delete`.
- [x] 1.4 Register the resource on the `Identity` domain; policies restrict management to `settings.rbac.manage`.
- [x] 1.5 Restrict grant keys to the scopable set (`devices.update`, `devices.cameras.view`, `devices.cameras.recordings.view`, `devices.cameras.ptz.control`).
- [x] 1.6 Add `devices.groups.assign` to the RBAC catalog; evolve the existing `Device :assign_to_group` into membership add/remove (bulk-capable) with its own policy on `devices.groups.assign`, separate from the general `:update` policy; migration grants `devices.groups.assign` to every built-in role and role profile holding `devices.update`.
- [x] 1.7 Add `platform.device_group_memberships` (device_uid, device_group_id, unique pair, cascading FKs) and its Ash resource; `Device` and `DeviceGroup` relate through it; migrate every non-null `Device.group_id` into a membership and drop the column; update readers of `group_id`.

## 2. Authorization
- [x] 2.1 Extend the actor authorization context to carry granted device group ids beside the permission `MapSet`.
- [x] 2.2 Load grants on the same path as `RBAC.permissions_for_user/2`; keep them in the same cache entry and bump the cache key namespace so stale entries from the old format cannot be read.
- [x] 2.3 Update every reader of the cached value for the new entry shape.
- [x] 2.4 Add a `granted_device_group` policy helper to `ServiceRadar.Policies`, alongside `partition_matches`, building the `exists()` over memberships for a permission key.
- [x] 2.5 Add the scoped `authorize_if` branch to a `policy action(:update)` on `Inventory.Device` (the ordinary `:update` action only), after the existing fleet-wide check; `:soft_delete`, `:restore`, `:gateway_restore` keep their existing checks and `:assign_to_group` leaves the general update policy.
- [x] 2.6 Extend cache invalidation to grant create/update/delete, user group membership changes, and device group creation, move and deletion.
- [x] 2.7 Expand grants to descendant groups when the context loads; cache `%{key => [device_group_id]}`; invalidate on group create/move/re-parent/delete (old and new ancestors).
- [x] 2.8 Expose the per-key granted group ids to camera policies (consumed by `add-camera-walls-and-dashboard-catalog`).

## 3. Interfaces
- [x] 3.1 Admin API endpoints for grant CRUD under the existing role-profile admin surface.
- [x] 3.2 Settings UI for managing grants (pick a user group, a device group, and the permissions).
- [x] 3.3 Disable rather than hide device write controls for devices outside the actor's scope, with the reason surfaced.
- [x] 3.4 Device group settings tree: create, rename, move, delete (refuse delete while members remain).
- [x] 3.5 Add or remove memberships in bulk from the device list and add memberships through CSV import (`device_groups` column of group paths).
- [ ] 3.6 Membership add/remove from the camera browser. Delivered by task 4.3 ("bulk add/remove device group membership" in the camera browser) of `openspec/changes/add-camera-walls-and-dashboard-catalog/tasks.md`; until then camera membership is managed from the device list and CSV import.

## 4. Tests
- [x] 4.1 Scoped user updates a device inside the grant, including one that is also in an ungranted group; is forbidden outside it and on a device with no group.
- [x] 4.2 A grant listing only `devices.update` does not confer `devices.delete`, `:soft_delete`, `:restore` or `:gateway_restore`.
- [x] 4.3 Existing fleet-wide operators and admins retain identical access (regression).
- [x] 4.4 Revoking a grant, and removing a user from the granted group, both take effect on the next request.
- [x] 4.5 A bulk execution of `:update` across mixed groups touches only granted rows (the filter-composition case); bulk delete, restore and assignment stay forbidden to a scoped actor.
- [x] 4.6 Grant creation rejects permission keys outside the catalog and non-scopable keys.
- [x] 4.7 A grant on a parent group covers children, including a child created after the context was cached; moving a child out revokes on the next request.
- [x] 4.8 A camera-view grant does not authorize device updates; a scoped writer cannot add or remove memberships.
- [ ] 4.9 Migration carries every existing `group_id` into exactly one membership; every role and profile holding `devices.update` gains `devices.groups.assign`.

## 5. Docs
- [x] 5.1 Document scoped device access in `docs/docs/rbac-and-roles.md`, including that it widens rather than narrows, covers descendant groups, and that device reads stay fleet-wide while camera viewing can be scoped.
