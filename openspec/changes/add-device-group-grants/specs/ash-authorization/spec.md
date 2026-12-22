## ADDED Requirements

### Requirement: Device Resource Authorization
Authorization of the ordinary device `:update` action SHALL evaluate the
fleet-wide permission check first and, only when that check does not authorize,
a resource-scoped check against the actor's granted device groups. The scoped
check MUST be expressible as an Ash `exists()` expression over the device's
group memberships, so an Ash bulk execution of `:update` is filtered by it and
touches only granted rows. The scoped check SHALL apply to no other action:
read, create, destroy, `:soft_delete`, `:restore`, `:gateway_restore` and every
other bulk action (delete, restore, assignment) keep their existing fleet-wide
checks. Adding or removing a device's group memberships SHALL go through the
existing `:assign_to_group` action, authorized only by the fleet-wide
`devices.groups.assign` permission and excluded from the general update
policy.

#### Scenario: Fleet-wide operator short-circuits the scoped check
- **GIVEN** an actor holding fleet-wide `devices.update`
- **WHEN** they update a device
- **THEN** authorization SHALL succeed on the fleet-wide check
- **AND** the scoped check SHALL NOT need to be evaluated

#### Scenario: Actor with no grants is unaffected
- **GIVEN** an actor with neither fleet-wide `devices.update` nor any grant
- **WHEN** they update a device
- **THEN** the request SHALL be rejected as forbidden, as before this change

#### Scenario: Scoped authorization composes as a filter
- **GIVEN** a scoped actor with a grant on one device group
- **WHEN** a bulk execution of `:update` is run across devices spanning several groups
- **THEN** only devices inside the granted group SHALL be affected

#### Scenario: Scoped grant does not reach other update-type actions
- **GIVEN** a scoped actor whose only write access is a grant of `devices.update`
- **WHEN** they soft-delete, restore or reassign a device inside the granted group, singly or in bulk
- **THEN** the request SHALL be rejected as forbidden

### Requirement: Actor Authorization Context Loading
The actor's authorization context SHALL carry, for each scopable permission key,
the granted device group ids including every descendant group, alongside the
effective permission set, loaded and cached on the same path.
Cache invalidation SHALL cover grant lifecycle changes, user group membership
changes and device group creation, moves and deletions in addition to the
existing role and profile changes.

#### Scenario: Granted group ids load with permissions
- **GIVEN** a user who is a member of a user group holding a grant
- **WHEN** their authorization context is loaded
- **THEN** it SHALL include both their effective permission set and the granted
  device group ids
- **AND** a second load within the cache TTL SHALL NOT re-query the database

#### Scenario: Grant change invalidates the cached context
- **GIVEN** a user whose authorization context is cached
- **WHEN** a grant affecting their user group is created, updated, or deleted
- **THEN** their cached context SHALL be invalidated
