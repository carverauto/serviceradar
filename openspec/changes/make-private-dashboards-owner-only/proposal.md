# Change: Make private dashboards owner-only

## Why

An authored dashboard marked Private can still be opened, and edited, by every user and group that holds a grant on it. The label says one thing and the access rule does another. Packaged dashboards already ignore grants while private.

## What Changes

- **BREAKING**: a private authored dashboard, and its panels, are open only to the owner and to holders of `analytics.dashboards.view_all`. Grants on it give no view, edit, listing, search or export access. They are kept, and apply again when the dashboard is shared.
- Adding a user or group grant to a private authored dashboard also makes it shared, in the same transaction, and the audit event says so.
- The dashboard's Sharing settings gain a visibility control. Choosing Private on a dashboard with grants says that the people and groups lose access until it is shared again.
- The policy editor says when a group's grant has no effect because the dashboard is private.
- The homepage audience warning treats a private dashboard as not visible to a group, even one with a grant.
- A migration changes every private authored dashboard that has a grant to shared, so nobody loses access on upgrade.

## Impact

- Affected specs: `authored-dashboards`
- Related pending changes: `add-dashboard-creator` said a grant gives access to any dashboard, and its scenario now excludes private ones. `improve-rbac-policy-editor` makes private packaged dashboards shared when view is granted, and this change does the same for authored ones. `add-camera-walls-and-dashboard-catalog` already treats private as owner and bypass only.
- Affected code: `ServiceRadar.Dashboards` grant checks and actions, web-ng `GroupAccess`, `UserAccess`, `Homepage`, the dashboard Sharing settings and the policy editor.
- Shared dashboards can be scheduled for email by any viewer with `analytics.reports.schedule`. View-only grantees of a converted dashboard who hold that permission can now schedule it.
- `analytics.dashboards.edit` alone no longer authorizes changes to a private dashboard or its panels. The pages already required read access first. `analytics.dashboards.delete` alone no longer authorizes archiving or deleting one: the actor must also be the owner or hold `analytics.dashboards.view_all`. Policy editor authority is unchanged.
