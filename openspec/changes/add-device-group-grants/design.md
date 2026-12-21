# Design: device group grants

## Context

Authorization today is a membership test over a flat set:

```elixir
# elixir/serviceradar_core/lib/serviceradar/identity/rbac.ex
def has_permission?(user, permission, opts \\ []) do
  MapSet.member?(permissions_for_user(user, opts), permission)
end
```

`Inventory.Device` consumes that directly:

```elixir
policies do
  read_with_permission(@devices_view_check)
  action_type_with_permission(:update, @devices_update_check)
  ...
end
```

There is no resource in the decision, so the answer is the same for every row.

The pieces needed to change that mostly exist:

| Piece | Status |
| --- | --- |
| "a list of devices" | `Inventory.DeviceGroup`; today one group per device via `Device.group_id`, made many-to-many by this change |
| "a group of users" | `Identity.UserGroup` + `Identity.UserGroupMembership` |
| row-scoped policy expressions in Ash | precedent: `ServiceRadar.Policies.partition_matches/0` builds an `expr()` comparing a resource attribute to `^actor(:partition_id)` |
| user group → device group grant | **missing — this change** |

## Goals / Non-Goals

**Goals**
- Let an admin grant a user group write access to a device group.
- Keep every existing operator/admin capability byte-for-byte unchanged.
- Keep the decision expressible as an Ash `expr()` so it also works as a read
  filter, not only as a yes/no check on a loaded record.

**Non-Goals**
- Scoping device *read* access. Devices stay readable fleet-wide under
  `devices.view`. The one scoped read is camera viewing (`devices.cameras.view`,
  `devices.cameras.recordings.view`), which widens access for users without the
  fleet-wide camera keys and is applied by
  `add-camera-walls-and-dashboard-catalog`. Restricting reads is a much larger blast radius
  (every list, every rollup, every SRQL query) and should be its own change.
- Per-device grants. The unit is the device group; a one-device group is the
  degenerate case.
- Reworking the permission catalog. Grants carry existing keys.

## Decisions

### Grant on device *group*, not on tags

The obvious cheap alternative is to authorize from a tag —
`tags.owner == "team-x"` — since the CSV import already writes tags.

Rejected: `tags` is writable by anyone holding `devices.update`. An actor with
scoped write access on one device could retag *that* device, or any device it
can already write, to widen its own scope. **Authorization must not read a field
that the authorized action can write.** Group membership is structural,
managed by its own assignment permission, not free-form user input, which is
why it is the right key.

### Membership is many-to-many

`Device.group_id` holds one group, which forces a choice between modelling
location, function (entrance cameras) or team. It is replaced by
`platform.device_group_memberships` (`device_uid`, `device_group_id`, unique
on the pair, both foreign keys cascading on delete). A migration inserts one
membership per non-null `group_id` and then drops the column. Tags remain for
ad-hoc selection but never for access.

### Additive policy, not a replacement

```elixir
policy action(:update) do
  authorize_if @devices_update_check                       # unchanged
  authorize_if expr(exists(group_memberships,
    device_group_id in ^actor(:granted_device_group_ids_for, "devices.update")))
end

policy action(:assign_to_group) do
  authorize_if @devices_groups_assign_check
end
```

The scoped branch is attached to the ordinary `:update` action only, not to
`action_type(:update)`: `:soft_delete`, `:restore` and `:gateway_restore` are
update-type actions too and keep their existing checks, so a scoped writer can
never delete a device (and retire its cameras). `:assign_to_group` is removed
from the general update policy and authorized only by its own permission.
Ash `authorize_if` short-circuits on the first passing check, so a fleet-wide
operator never pays for the second branch, and no existing user loses access.
A user with *no* grants gets `[]`, so the `exists()` is false; a device with no
memberships is unaffected either way. Because it is an `expr()`, an Ash bulk
execution of `:update` is filtered by it and touches only granted rows; every
other bulk action (delete, restore, assignment) stays fleet-wide only.

### Load grants beside permissions, in the same cache

`RBAC.permissions_for_user/2` already runs a two-tier cache (process dictionary
→ shared ETS via `RBAC.Cache`, TTL'd, falling back to a DB query), and
`invalidate_user_cache/1` already broadcasts invalidation when a user's role or
profile changes.

Granted device group ids are looked up on the same path and cached in the same
entry, so the cache value becomes a struct rather than a bare `MapSet`. That is
the only breaking-ish detail in the change: anything reading the cached value
directly must be updated, and the cache entry format change means stale entries
must be invalidated on deploy (bump the cache key namespace).

Invalidation must additionally fire when:
- a grant is created, updated, or deleted,
- a user's membership in a granted user group changes,
- a device group is created, moved or deleted.

### Why not `partition_id`

`partition_matches()` is the closest existing primitive, but partitions are
one-per-actor (an address-space context), whereas ownership is many-to-many — a
user can be in two teams, a device group can be granted to several groups. It
also would not survive a user belonging to two owning teams.

### Grants cover descendant groups

`DeviceGroup` is a tree (`parent_id`). A grant on a group covers the group and
every descendant. Descendants are expanded when the actor context loads, so the
cached value maps each permission key to a flat list of group ids and every
policy stays one `exists()` over memberships against that list. Creating,
moving or deleting a group invalidates the contexts of users holding grants on
it or its ancestors (for a move, under both the old and the new parent), so a
new child of a granted region is covered on the next request.

### Grants carry per-key group lists

A grant lists permission keys, and only a fixed set is scopable:
`devices.update`, `devices.cameras.view`, `devices.cameras.recordings.view`.
The cached context therefore holds `%{key => [device_group_id]}` rather than one list,
so a grant of camera viewing never authorizes a device update.

### Group assignment is its own permission

The rule above ("authorization must not read a field the authorized action can
write") applies to membership too. The existing `Device :assign_to_group`
action evolves from setting `group_id` into adding and removing memberships
(bulk-capable); no parallel action is added. It gets its own policy on the
non-scopable `devices.groups.assign` permission instead of the general
`:update` policy, and `:update` accepts no membership input. Every built-in
role and role profile holding `devices.update` today can assign groups through
`:assign_to_group`, so a migration grants each of them `devices.groups.assign`
and no existing operator loses that ability. A scoped user
therefore cannot add or remove memberships to change its own scope.
Membership changes are offered in the device list, the camera browser and CSV
import (a `device_groups` column naming one or more group paths).

### Group management UI

No web-ng page manages device groups today. Settings gains a tree to create,
rename, move and delete groups (deleting a group with members requires
removing them first), next to grant management.

## Risks

- **Widening rather than narrowing.** This change only adds access. The failure
  mode to test for is a grant conferring more than its permission list says —
  e.g. a grant of `devices.update` must not enable `devices.delete`. The grant's
  permission list has to be checked, not just its existence.
- **Read/write asymmetry is deliberate but surprising**: a scoped user can see
  devices it cannot edit. The UI must disable rather than hide, so the boundary
  is legible.
- **Cache correctness.** A missed invalidation on grant revocation leaves write
  access live for the TTL. Revocation tests should assert the cache is cleared,
  not just that the row is gone.
