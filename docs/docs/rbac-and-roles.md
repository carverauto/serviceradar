---
title: Roles & Permissions
---

# Roles & Permissions

ServiceRadar uses role-based access control (RBAC) to decide what each signed-in
user can see and do. Every user is assigned a **role**, and every role grants a
set of **permissions** drawn from a fixed permission catalog. Administrators can
also create **custom role profiles** for individual users or reusable user
groups. Fleet-wide permissions combine one base profile with the profiles from
all current group memberships. [Device group grants](#scoped-device-access-with-device-groups)
can give a team edit access to specific devices.

This page is for operators and administrators who manage who can do what. For sign-in methods, see
[Authentication](./auth-configuration.md). For mapping identity-provider
groups onto these roles and profiles, see
[Group Permission Mapping](./group-permission-mapping.md).

## The four built-in roles

ServiceRadar ships with four built-in roles. Each is progressively more
privileged: `admin` can do everything `operator` can, `operator` can do
everything `helpdesk` can, and so on.

| Role | Intended for | What it can do |
| --- | --- | --- |
| `viewer` | Read-only stakeholders | View dashboards, devices, services, observability data (logs, metrics, traces, events, NetFlow, alerts), rules, the playbook catalog, Ansible operation history, and northbound action history. Export device inventory and view its own CLI sessions. Cannot change anything. |
| `helpdesk` | First-line responders | Everything a `viewer` can do, **plus** acknowledge and resolve alerts. |
| `operator` | Day-to-day operations staff | Everything `helpdesk` can do, **plus** create and update devices, services, observability rules, sweep groups, integrations, SNMP profiles, and NetFlow settings. Run sweeps, discovery, services, reviewed Ansible playbooks, and northbound actions. View settings pages and the audit/security event stream. Operators generally cannot perform destructive auth/security actions or manage RBAC. |
| `admin` | Platform administrators | Full access. Everything `operator` can do, **plus** manage users, roles, and auth settings; manage RBAC role profiles; manage [Sysmon profiles](./sysmon-profiles.md#api-and-cli), credentials, outbound mail, camera recording and archive storage, plugins, edge packages, jobs, remote-access targets and host keys; approve plugin packages and northbound providers; open and review remote-access sessions; and manage audit/security state. |

Permissions below are the building blocks for built-in roles and custom role
profiles. The effective base and group-profile rules are described below.

## The permission catalog

Internally, access is enforced through a canonical **permission catalog**.
Permissions are grouped by functional area, and each permission declares its
**default roles** -- the built-in roles that receive it out of the box.

The catalog covers these areas:

| Area | Examples of what it controls |
| --- | --- |
| **Analytics** | Viewing analytics dashboards; managing saved queries. |
| **Devices** | Viewing, creating, updating, assigning to device groups, bulk-editing, importing/exporting, and deleting devices; watching live camera video; viewing recorded camera footage and placing or releasing recording holds; opening device consoles; all SSH/RDP/app/TCP remote-access actions, recordings, and file transfers. |
| **Services** | Viewing, creating, updating, deleting, and running service checks. |
| **Observability** | Viewing logs, metrics, traces, events, NetFlow, alerts, and optional scoped SRQL cases/recommendations (`observability.cases.view`, `observability.recommendations.view`); creating/updating/deleting observability rules; acknowledging and resolving alerts. |
| **Settings** | Viewing settings; managing users and auth; changing own local password; managing personal API credentials and MCP access; managing RBAC; managing networks, NetFlow, integrations, credentials, outbound mail (`settings.mail.manage`), camera recording and archive storage (`settings.recording.*`), SNMP/Sysmon profiles, [visibility profiles](./visibility-profiles.md), jobs, plugins, edge packages, remote-access host keys and targets; viewing and managing the audit/security state. See [Outbound Mail](./outbound-mail.md) and [Camera Recording & NVR](./camera-recording.md). |
| **Plugins** | Viewing, staging, approving, and assigning plugin packages. |
| **Ansible** | Viewing/managing AWX controllers and playbook repositories; viewing canonical operation history; launching reviewed playbooks; authorizing operation cancellation. See the [Ansible RBAC reference](./ansible.md#rbac-reference) for weekly delegation permissions. |
| **Northbound Actions** | Viewing, managing, launching, and cancelling provider-neutral northbound actions; managing event handlers. |
| **Network Ops** | Triggering on-demand sweeps and discovery jobs. |
| **CLI Sessions** | Approving CLI device authorizations; viewing and revoking your own (or any) CLI sessions; managing CLI auth policy. |
| **Dashboards** | Publishing, enabling, and disabling dashboard packages via the API. |
| **Field survey** | Opening ingest streams and uploading room artifacts for owned sessions. |
| **Declarative checks** | Viewing, authoring, importing, exporting, and running ephemeral test evaluations on declarative service and posture check graphs. |
| **Solution packs & catalog** | Browsing the solution pack catalog, installing/upgrading/exporting packs, managing signed release and GitOps catalog repositories, and running GitOps syncs. |

As a rule of thumb:

- **View** permissions default to all four roles, except opt-in scoped SRQL provider permissions (`observability.cases.view`, `observability.recommendations.view`), which have no default roles, and admin-scoped views noted below.
- **Create/update/run** permissions default to `operator` and `admin`.
- **Acknowledge/resolve alerts** defaults to `helpdesk`, `operator`, and `admin`.
- **Destructive, security-sensitive, and administrative** permissions
  (user management, RBAC, credentials, plugin approval, remote access, audit
  state, CLI policy) default to `admin` only.

### SRQL and detail-page access

SRQL queries require the effective view permission for the requested data
domain, including queries loaded by detail pages, pagination, related data,
and previews. Signing in or opening a direct detail URL does not grant access
to a domain omitted from the user's effective permissions. Related data can
require a different permission from the main record.

On a device's **Interfaces** tab, viewers can see favorite stars, metric
collection status, and available charts for favorites. If settings fail to
load, the table marks collection status as unavailable.

Changing favorites or metric settings on the tab or the interface detail
page requires fleet-wide `devices.update`. This also applies to bulk edits
and **Enable collection** for favorites. ServiceRadar checks your current
permissions on each edit and again before saving queued metric toggles.
If you lose access or ServiceRadar cannot verify your account, it rejects
the edit, discards pending toggles, and restores the previous row states.
On the interface detail page, the editing controls disappear. For Sysmon
metrics, **Selected** and **Hidden** show the saved chart choices in place
of the toggles. Viewers who open the page without edit access see disabled
toggles.

Gateway details require `devices.view` for both live registry information and
stored records. Users without it are redirected to the dashboard with a
permission error.

Cluster node details (`/settings/cluster/nodes/:node_name`) require
`settings.view`, matching the Cluster Status page. Users without it are
redirected to `/settings/profile` with a permission error.

Running interactive MTR traces (single, run again, bulk, or from a device page)
requires `scans.execute`, checked on each event. Bulk MTR SRQL target queries
also require the caller's view permission for the queried entity.

Optional scoped SRQL reads for `in:cases` and `in:recommendations` are gated by
`observability.cases.view` and `observability.recommendations.view`,
respectively. Neither permission is assigned to any built-in role; grant each
independently through a custom role profile once a provider adapter is
configured (see
[Scoped SRQL read adapters](https://github.com/carverauto/serviceradar/blob/staging/docs/srql-provider-reads.md)).

### Live camera video

Listing a camera in live inventory requires `devices.cameras.view`, either fleet-wide from the role
profile or through a
[device group grant](#managing-device-groups-and-grants) on a group the camera's device is in.
It covers listing and counting cameras, opening a camera relay, the WebRTC and
websocket video streams, and the camera previews on the Cameras page, the
dashboard, device pages, and the topology map. A user with only grants sees only
the cameras in their groups: any other camera is reported as not found, as if it
did not exist. Opening a relay makes an agent pull the camera's stream, so the
check runs in core as well as in the web UI and API.

Every built-in role has it fleet-wide. `devices.view` alone does not show
cameras, and `devices.cameras.view` does not need `devices.view`. When this
permission was introduced, custom profiles that already granted `devices.view`
were given it, so upgrading did not change who can watch cameras.

A change to a grant or to a device's groups applies to the next request.
Open websocket streams check access about once a second and close if the
viewer loses access. Live pages check about every 15 seconds. On the Cameras
page, losing live access empties that camera's slot and leaves the other
viewports in place. The server checks WebRTC access on connection and
reconnection. An established stream ends when the page drops the tile or
the viewer leaves.

The entity-to-permission mapping and scope authorization contract are owned by
`ServiceRadarWebNG.SRQL.EntityAccess` in
`elixir/web-ng/lib/serviceradar_web_ng/srql/entity_access.ex`.

### Camera recording, holds, and storage settings

Recorded camera playback, evidence holds on `/cameras/:camera_source_id/recordings`,
and operator administration under **Settings -> System -> Camera Recording ->
Recording & Storage** (`/settings/recording`) use dedicated permissions separate
from live video (`devices.cameras.view`). All five camera recording permissions
default to `admin` and can be delegated individually through custom role
profiles (see [Camera Recording & NVR](./camera-recording.md)):

| Permission | Grants | Default roles |
| --- | --- | --- |
| `devices.cameras.recordings.view` | Open `/cameras/:camera_source_id/recordings` (Timeline and Published modes), inspect recording metadata and timeline coverage, issue HLS VOD playlists, fetch clip thumbnails, and stream verified recorded footage (`auto`, `local`, or `archive`). Can also be given for one device group with a grant. | `admin` |
| `devices.cameras.recordings.hold` | Required for [recording holds](#recording-holds) on the Timeline and for **Accept Archive Loss** on `/settings/recording?tab=health` when an entry is covered by an active hold. | `admin` |
| `settings.recording.view` | Open `/settings/recording` and inspect NVR installation and recovery-gate status, per-member desired and applied storage budgets (`NVRStorageSettings`), immutable archive destination generations, redacted credential names, per-camera block locations and hold-pin status, recording policies, local and object retention projections, storage usage, daily transfers, cost estimates, and health summaries. | `admin` |
| `settings.recording.manage` | Register immutable `operator:<name>` archive destination generations, choose the active destination, toggle `archive_enabled`, set or clear the storage price (`?tab=storage`), configure per-camera `CameraRecordingPolicy` assignments (`?tab=policy`), edit deployment local and object `retention` settings (`?tab=retention`), and configure per-member `NVRStorageSettings` local byte budgets and reserves (`?tab=recorders`). | `admin` |
| `settings.recording.operate` | Start supervised recorder operations (bounded camera captures, block archive uploads, destination connectivity tests, and local or archive retrieval checks) and execute audited **Health** tab dispositions (`?tab=health`: quarantined block export/preserve intent, confirmed `operator_quarantine` delete intent, missing archive copy re-archive, and missing archive copy loss acceptance). | `admin` |

### Recording metadata and footage

The recording catalog includes timeline coverage, clip lists and holds.
You can read it for cameras you have playback access to, or for the entire
fleet with any [recording settings permission](#camera-recording-and-storage-settings).

Opening a camera's Recordings page, requesting a timeline or archive
playlist, fetching clip thumbnails, searching clips, or reading recorded footage
requires `devices.cameras.recordings.view`, fleet-wide or through a
[device group grant](#managing-device-groups-and-grants) that covers the camera. Live-video
permission (`devices.cameras.view`) does not grant it. Each inventory, coverage, playlist,
thumbnail, or fragment request reloads the user's persisted active account and
current permissions, so cached authority does not preserve revoked access, and
fragment responses repeat authorization before releasing bytes. Recording-read
access does not grant hold placement, export, or `/settings/recording` access.

### Recording holds

Placing or releasing an investigation or export hold from the camera Timeline
requires fleet-wide `devices.cameras.recordings.hold` together with
`devices.cameras.recordings.view` for that camera, fleet-wide or through a grant. Holds keep at least
one verified copy of every covered block until explicitly released: when a
verified archive copy exists, the hold pins the archive copy so the local copy
remains evictable under the local byte budget and maximum local age; in
local-only mode, before archive verification completes, after archive expiry or
reaping, or if a held archive copy is found missing while the local copy
remains, the hold pins the local copy. Accepting the loss of a missing archive
copy on `/settings/recording?tab=health` when a hold covers the entry also
requires `devices.cameras.recordings.hold`. Holds are placed and released on the
camera Timeline, not in Settings; `/settings/recording` displays active hold
counts, held and non-reapable byte capacity impact on `?tab=retention`, and
per-block hold-pin status on `?tab=cameras`.

### Camera recording and storage settings

Opening `/settings/recording` requires at least one of
`settings.recording.view`, `settings.recording.manage`, or
`settings.recording.operate`. These permissions can only be assigned fleet-wide.
Camera source and relay-eligible stream profile lists on `?tab=cameras` and `?tab=policy`
are limited to cameras covered by [live camera access](#live-camera-video).

Selecting or changing the writer, optional reader, or optional retention delete
`s3_compatible` archive credential on `/settings/recording?tab=archive`
additionally requires `settings.credentials.manage` (see
[Credential Management](./credentials.md#camera-archive-storage)), because
listing reusable credentials is governed by that permission. A user holding
`settings.recording.manage` without `settings.credentials.manage` can register
and activate archive destinations and toggle `archive_enabled`, while the
credential selectors render as disabled with only the bound credential's
redacted name and an explanation of the missing permission.

Every state-changing LiveView event, Core action, and operations call re-checks
the specific permission for that operation (`manage` versus `operate`, plus
`devices.cameras.recordings.hold` when accepting archive loss on a held entry)
against the current actor rather than relying on mount-time access. None of the
`settings.recording.*` permissions alone grant [playback](#recording-metadata-and-footage)
or the ability to [place or release holds](#recording-holds).
Playback or hold access does not open `/settings/recording`.

No RBAC permission opens, closes, or modifies the deployment recovery gate from
the UI or API. The view reports Core and NVR recovery-gate state read-only; gate
changes remain under deployment control outside CNPG backups and GitOps rollback
(see [Camera Recording & NVR](./camera-recording.md) and
[NVR runtime and replicated storage](https://github.com/carverauto/serviceradar/blob/staging/docs/nvr-runtime.md#deployment-recovery-gate)).

### Declarative checks and solution packs

Declarative service and posture checks (`/settings/declarative-checks`) and the
Solution Packs catalog (`/catalog` and `/settings/catalog`) are governed by
dedicated permissions in `ServiceRadar.Identity.RBAC.Catalog` (see
[Solution Packs & Declarative Checks](./solution-packs.md)):

| Permission | Grants | Default roles |
| --- | --- | --- |
| `declarative_checks.view` | View declarative service and posture checks, target verdicts, and secret-free canonical JSON exports. | `viewer`, `helpdesk`, `operator`, `admin` |
| `declarative_checks.manage` | Create, update, import, delete, and bind credentials to declarative service and posture checks. | `operator`, `admin` |
| `declarative_checks.evaluate` | Execute bounded ephemeral **Test Run** evaluations on declarative check graphs without mutating `ServiceState` or opening incidents. | `operator`, `admin` |
| `catalog.view` | Browse built-in, signed release, and GitOps solution packs and inspect installed pack status. | `viewer`, `helpdesk`, `operator`, `admin` |
| `catalog.packs.install` | Install, upgrade, detach, and uninstall solution packs and bind pack `credential_slots`. | `operator`, `admin` |
| `catalog.packs.export` | Export secret-free `.srpack` archives and directory trees from authored checks, rules, and dashboards. | `operator`, `admin` |
| `catalog.repositories.manage` | Add, edit, enable, disable, and remove signed release catalog (`:release_catalog`) and private GitOps (`:gitops_tree`) repository sources. See [repository credentials](./credentials.md#repository-credentials) for changes that also require `settings.credentials.manage`. | `admin` |
| `catalog.gitops.sync` | Push secret-free solution pack trees to connected Git repositories and pull environment promotions (`dev -> staging -> prod`). | `operator`, `admin` |

For both inline and saved checks, **Test Run** checks each `srql_query` against
the caller's entity permissions after applying input overrides and substituting
target values. Camera queries use the caller's camera scope. Dashboard queries
require `analytics.dashboards.view_all`, even for callers who can view their own
or shared dashboards. If any query is denied, the whole run stops and the API
returns HTTP 403. Scheduled checks continue to run as the system.

Installing a solution pack with optional Wasm `plugin_dependencies` never
auto-approves staged Wasm capabilities; staging and approving plugin packages
still require `plugins.stage` and `plugins.approve`. For the separate permissions
needed to stage SDK dashboards, approve them, and create managed routes, see
[Stage and approve dashboard packages](./solution-packs.md#stage-and-approve-dashboard-packages).

## Custom role profiles

When the built-in roles do not match a team's needs, an administrator can create
a **custom role profile**: a named bundle of specific permission keys. A profile
assigned directly to a user becomes that user's base profile instead of the
system profile for their built-in role. If no direct profile is assigned, the
built-in role's system profile remains the base.

A reusable user group can also have one role profile. Every current membership
adds that group's profile permissions to the user's base permissions. Membership
in several profiled groups produces the set union of all those permissions, so a
permission granted through more than one profile has no additional effect. A
group profile augments the base profile; it does not replace it.

If ServiceRadar cannot read the base profile, group memberships, or group
profiles, users with a directly assigned profile receive **no fleet-wide
permissions** for that check, even if their built-in role is `admin`. Users
without a directly assigned profile retain only their built-in role's permissions.

For users with a directly assigned profile, ServiceRadar discards the failed
result and checks again on the next request. If a live page or socket opened
during the failure, reload the page or reconnect the socket after access
recovers to refresh its permissions.

Users relying on a built-in profile get personal API credentials
(`settings.api_credentials.manage`) and MCP (`settings.mcp.manage`) because
those default to every role. Omit them on a directly assigned custom profile to
hide **Settings -> API Credentials**, **MCP Sessions**, and to refuse `/mcp`
and MCP OAuth consent. Omit `plugins.view` on the same profile to hide
**Dashboard Packages** and the Edge Ops add-on catalog.

The four built-in roles also exist as system role profiles (`Admin`,
`Operator`, `Helpdesk`, `Viewer`). System profiles cannot be edited or deleted;
custom profiles can.

### Managing role profiles in the UI

Role profiles are managed under **Settings -> Auth/Users**:

- **Settings > Auth > RBAC** - browse the permission catalog and create, edit,
  or delete custom role profiles. Each profile is given a name, an optional
  description, and a checklist of permissions. The same page lists reusable
  user groups, where an administrator can assign or clear one group role profile.
- **Settings > Auth > Users** - view users and assign each user a role or a
  custom role profile.

Managing role profiles requires the **Manage RBAC policies**
(`settings.rbac.manage`) permission; managing users requires **Manage users and
auth** (`settings.auth.manage`). Loading group assignments also requires
`identity.user_groups.view`, and changing them requires
`identity.user_groups.manage`. The manage permissions default to `admin`;
group viewing defaults to `operator` and `admin`.

### Managing dashboard audiences for a group

From **Settings > Auth > RBAC**, select **Dashboards** beside a user group to
manage that group's explicit view grants. Authored dashboards and installed
dashboard packages are loaded and paged independently.

This surface is not an exclusive access list:

- A public authored dashboard is already available to users with analytics
  access, while a public packaged dashboard is available to authenticated users.
  Public rows are read-only here, and no redundant group grant is created.
- An explicit `view` grant can be added or removed. An existing `edit` grant is
  stronger, remains read-only in this editor, and is never downgraded or removed
  by the view control.
- Source-wide `view_all` permissions can grant access independently of the
  selected group's explicit grant.
- The group editor omits inherited access. Review
  [folder grants](./self-authored-dashboards.md#sharing-and-access) in the
  dashboard library.
- Granting group view to a private dashboard changes its visibility to
  Shared. Removing that grant does not automatically make it private again.
- The editor flags inactive grants on private authored dashboards. Before
  adding another group, review which grants will reactivate under
  [Sharing and access](./self-authored-dashboards.md#sharing-and-access).

Changing an authored dashboard audience requires `settings.rbac.manage`,
`analytics.dashboards.share`, and authority over that target as its owner,
through a direct `edit` grant on a shared or public dashboard, an `edit` grant
inherited from its folder on a shared dashboard, or through
`analytics.dashboards.edit`. The last option lets a policy editor share a
private dashboard with a group even without permission to open it.
Changing a packaged dashboard audience similarly requires
`dashboards.packages.share` and target authority as owner, through a direct or inherited
`edit` grant, or through `dashboards.packages.view_all`.

The editor reloads current server state before applying a change. If another
administrator or a dashboard-local sharing control changed the same row after it
was displayed, the stale operation is rejected and the affected list reloads.

### Managing role profiles via the API

Role profiles can also be managed programmatically through the admin API
(API key or bearer token, with the same RBAC permission required):

| Method | Endpoint | Purpose |
| --- | --- | --- |
| `GET` | `/api/admin/role-profiles/catalog` | List the full permission catalog. |
| `GET` | `/api/admin/role-profiles` | List all role profiles. |
| `GET` | `/api/admin/role-profiles/:id` | Show one role profile. |
| `POST` | `/api/admin/role-profiles` | Create a custom role profile. |
| `PATCH` | `/api/admin/role-profiles/:id` | Update a custom role profile. |
| `DELETE` | `/api/admin/role-profiles/:id` | Delete a custom role profile. |

A create or update request supplies a `name`, an optional `description`, and a
`permissions` array of permission keys (for example `devices.view`,
`services.run`). Use the `catalog` endpoint to discover valid keys.

A user always has a built-in role (the rung) and may have a directly assigned
role profile. The direct profile replaces the built-in system profile as the
user's base; profiles assigned through current user-group memberships are then
added to that base. Mapping an IdP group onto a profile does **not** require
putting that profile in the default-role dropdown. That dropdown is only the
four built-in rungs. See
[Group Permission Mapping](./group-permission-mapping.md).

## Scoped device access with device groups

Role profiles grant permissions across the whole fleet. A **device group
grant** gives the members of one user group a permission on only the devices in
one device group, for example letting a site team edit the devices at their own
site.

Device groups form a tree (a region containing sites, a site containing
closets). A device can belong to any number of groups. A grant on a group also
covers every group below it, including groups created later; moving a group out
from under a granted parent removes that coverage on the members' next request.

A grant accepts four permission keys. `devices.update` allows ordinary edits such as changing a device's name, tags or
metadata when **any** of its groups is covered. When a user relies on a grant
to update several devices at once, only covered devices are updated. The
**Bulk Edit** button in the device list still requires `devices.bulk_edit`.

`devices.cameras.view` shows the cameras whose device is in a covered group and
their live video. `devices.cameras.recordings.view` opens those cameras'
recordings, timelines, thumbnails, clips and clip search. Each is separate, and
neither needs any fleet-wide permission. `devices.cameras.ptz.control` (**Move
cameras**) allows moving those cameras, and takes effect only for cameras whose
live video the user may also see. The Cameras page and SRQL
`in:cameras` queries use [live camera access](#live-camera-video) for
inventory, counts and pagination.

A grant never confers deleting, restoring or bulk-deleting devices, keeping a
deleted device deleted, or changing group membership. Those stay fleet-wide
permissions.

Grants only **widen** access. Someone whose role profile already holds a
permission keeps it for every device; a grant cannot take it away. Device
**reads** are not scoped: device lists and details stay governed by the
fleet-wide `devices.view` permission.

Changing membership needs `devices.groups.assign` (**Assign devices to
groups**), a fleet-wide permission that no grant can confer. A scoped editor
without this separate permission cannot move devices into their own scope. Every
built-in role and role profile that held `devices.update` when this permission
was introduced was given `devices.groups.assign` too.

On a device's page, a user who can edit some devices through a grant sees the
**Edit** control disabled, with the reason, on devices outside their groups.

### Managing device groups and grants

Use **Settings > Auth > Device Groups** (`settings.rbac.manage`) to:

- create, rename and move device groups. A group cannot move under itself or one
  of its own descendants, and a group cannot be deleted while it still has
  member devices or child groups;
- grant a user group permissions on a device group. Saving a grant for the same
  user group and device group again replaces its permissions.

To add or remove memberships, select devices in the device list and choose
**Groups**. Changing the applied query clears an all-matching selection.
The camera browser does not offer group membership yet.

CSV imports can add memberships to existing groups with `devices.groups.assign`.
In the `device_groups` column, separate groups with `;` or `|` and path levels
with `/`, as in `Region West / Site 12; Entrance cameras`. Imports never create
groups or remove memberships. Paths are case-insensitive. If any path is
unknown or ambiguous, the import reports the row, keeps the imported device
and adds none of that row's memberships.

Upgrades preserve each existing device group assignment as a membership.
JSON:API clients should stop requesting the device's `group_id` attribute and
`group` relationship and the device group's `device_count` attribute.

Grants are also available through the admin API:

| Method | Endpoint | Purpose |
| --- | --- | --- |
| `GET` | `/api/admin/device-group-grants` | List grants; `?user_group_id=` limits the list to one user group. |
| `GET` | `/api/admin/device-group-grants/:id` | Show one grant. |
| `POST` | `/api/admin/device-group-grants` | Create a grant from `user_group_id`, `device_group_id` and `permissions`. |
| `PATCH` | `/api/admin/device-group-grants/:id` | Replace a grant's `permissions`. |
| `DELETE` | `/api/admin/device-group-grants/:id` | Delete a grant. |

Creating, changing or deleting a grant takes effect on the affected users' next
request and is recorded in the audit log.

## How roles are assigned to users

Each user record carries a built-in role and, optionally, a direct role profile.
Assign or change those from **Settings > Auth > Users**, or let SSO apply them
from **Settings > Authorization** mappings on each sign-in. Assign a role
profile to a reusable user group from **Settings > Auth > RBAC**; every current
member receives that profile's permissions in addition to their base profile.

When a user's role, direct profile, group membership, group profile, or a
profile's permission list changes, ServiceRadar invalidates the affected RBAC
caches after the change commits. Sensitive operations reload the user's current
memberships and profiles instead of trusting permissions retained by an older
page or session. Removing or deleting a profile clears both direct-user and
user-group assignments that referenced it.

## Recommendations

- Give most people `viewer` or `helpdesk`; reserve `operator` for staff who
  actively maintain inventory and rules.
- Keep the number of `admin` accounts small -- that role can manage users,
  credentials, plugins, and remote access.
- Use a custom role profile when a team needs an unusual mix of permissions
  (for example, view-everything plus run sweeps but no editing).
