# Ansible provisioning API

The ServiceRadar JSON API manages reusable credentials, credential rules,
controller registrations, and Git playbook repositories. It also exposes the
canonical operation launch flow and human review of exact AWX memberships and
template bindings. All paths below start with `/api/admin`.

This foundation does **not** create upstream AWX organizations, projects,
inventories, inventory sources, credentials, or job templates. Those objects
must already exist. Binding review currently supports **non-callback bindings
only**. The [Terraform provider](./terraform-provider.md) currently covers four
families: credential secrets, credential rules, controllers, and repositories.
It does not approve authority or launch operations.

For installation versus post-install configuration, ordered verification, and
recovery boundaries, see [Declarative environments](./declarative-environments.md).

## Authentication and permissions

Use a user-bound API key in `X-API-Key`, or an access/API bearer token in
`Authorization: Bearer ...`. The user must be active. Token capabilities and
account RBAC both apply: `read` permits reads, while `write` or `admin` permits
mutations subject to RBAC. Narrow scopes remain restricted to their allowed
routes; an empty API bearer scope grants no configuration access.

| Action | Required RBAC permission |
| --- | --- |
| Read or manage credentials and rules | `settings.credentials.manage` |
| Read or manage controllers | `ansible.controllers.manage` |
| Create a controller, set or replace a token reference, or change the address, agent, or TLS verification while a token remains bound | `ansible.controllers.manage` and `settings.credentials.manage` |
| Read repositories, sync status, or template bindings | `ansible.catalog.view` |
| Manage repositories or request synchronization | `ansible.repositories.manage`, plus `ansible.catalog.view` to update, delete, or synchronize an existing repository |
| Change a repository's Git URL while a credential remains bound | Repository update permissions plus `settings.credentials.manage` |
| Read operations or inventory memberships | `ansible.runs.view` |
| Prepare an operation | `ansible.runs.launch` |
| Submit an operation | `ansible.runs.launch` and `ansible.runs.view` |
| Resolve agents or a group | `ansible.runs.launch` and `devices.view` |
| Weekly delegations | See [Ansible schedule permissions](./ansible.md#rbac-reference). |
| Approve memberships, release them from quarantine, or revoke bindings | `ansible.controllers.manage` |
| Prepare or create bindings | `ansible.controllers.manage`, plus [additional permissions for extended approvals](./ansible.md#binding-lifetime) |
| Prepare or approve Linux package maintenance | `ansible.controllers.manage`, `ansible.catalog.view`, `ansible.runs.view`, and `devices.view` |

If a change requires `settings.credentials.manage` and the caller lacks it,
the API returns a validation error on the affected controller or repository
field. Clearing an optional reference with JSON `null` requires only the
usual update permissions in the table. For repositories that includes
`ansible.catalog.view` because the API reads the repository before writing.

All weekly routes require a human principal. The same rule applies when you
resolve agents or groups, prepare, launch or cancel an operation, or change
memberships or bindings. These actions reject requests associated with an
OAuth client.
Configuration CRUD can use an appropriately scoped OAuth client.

An administrator signed in to the web UI can approve memberships and review,
create, or revoke bindings under **Settings → Ansible** without an API token; the
UI calls the same services with the same permissions (see the
[operator guide](./ansible.md#5-approve-awx-memberships)).

## Configuration lifecycle

Each collection supports `GET` and `POST`; its `/{id}` path supports `GET`,
`PATCH`, and guarded `DELETE`. IDs are exact ServiceRadar UUIDs.

| Collection | Additional actions and constraints |
| --- | --- |
| `/network-credential-secrets` | `POST /{id}/rotate` accepts a `values` object. Secret material is write-only and stored through the unified encrypted credential model. Deletion requires no remaining usage. |
| `/network-credential-rules` | `POST /{id}/enable` and `/disable`. Deletion requires a disabled rule, no unexpired issued/active broker grants, and no remaining consumer references. Historical grants remain retained. |
| `/ansible-controllers` | `POST /{id}/enable` and `/disable`; `GET /{id}/readiness`. Deletion requires a disabled, unused controller, including no retained execution references. Dependency checks also require catalog read authority. |
| `/ansible-repositories` | `POST /{id}/sync` returns `202` with `scheduled` or `already_scheduled`; `GET /{id}/sync` reports observed status. Catalog entries prevent deletion. |

You can replace `sync_credential_secret_id` but cannot clear it. A blank string
or JSON `null` returns HTTP 400 on `POST` and leaves the reference unchanged on
`PATCH`. The API neither accepts nor returns the deprecated
`credential_secret_id`, which supplies the sync credential if the sync field
is empty. Submitting a sync ID updates the deprecated copy even when the ID
matches the stored sync field. Terraform sends the ID when creating or
updating a controller. A no-op apply leaves both fields untouched.

New or changed token references must identify AWX credentials. The check skips
unchanged references and the current sync credential submitted for sync.
Selecting it for execution or callback still triggers the check. See
[AWX / AAP](./credentials.md#awx--aap) for accepted credential kinds and
permissions when resubmitting an ID.

Controller readiness reports observed health and configured credential
references. It makes no upstream request and does not establish launch
readiness. Repository creation/updates may schedule catalog synchronization;
registration and synchronization do not approve or execute playbooks.

Repositories accept `name`, `description`, `git_url`, `git_ref`,
`sync_interval_seconds`, and nullable `credential_secret_id`. Non-null repository
credentials are currently rejected. The API and Settings validate every supplied
Git field, even if unchanged. Both fields require UTF-8 without surrounding whitespace.

- `git_url` (4096 bytes maximum) must be a public HTTPS URL with a host and
  no embedded credentials, query or fragment. Redirects must stay on HTTPS.
- `git_ref` (255 bytes maximum, default `main`) must be a Git branch or tag
  name without whitespace or control characters. Use the short name, such as
  `release/stable`. Each sync looks for an exact branch match first, then an
  exact tag match. If neither exists, the sync reports a `git_ref` error.

The minimum sync interval is 60 seconds. List pagination returns `items` and `next_cursor`;
send that cursor as `after`, with an optional `limit` from 1 to 500.

This controller registration example is entirely synthetic. Its agent and
credential UUIDs must refer to existing ServiceRadar records in a real request:

```http
POST /api/admin/ansible-controllers
Content-Type: application/json
Idempotency-Key: 11111111-2222-4333-8444-555555555555

{
  "name": "Example AWX",
  "base_url": "https://awx.example.com",
  "agent_id": "example-edge-agent",
  "sync_credential_secret_id": "22222222-3333-4444-8555-666666666666",
  "execution_credential_secret_id": "33333333-4444-4555-8666-777777777777",
  "enabled": true
}
```

## Concurrency, retries, and status codes

Singular configuration resource reads and successful body-returning mutations return an
`ETag`. Send it verbatim in `If-Match` to prevent concurrent overwrites. The
header is required for repository updates and all configuration deletions. It
is optional for existing credential/controller updates, secret rotation, and
enable/disable actions. Successful deletion returns `204` without a body.

Repository creation requires a UUID `Idempotency-Key`. The key is optional on
credential/rule/controller creation and secret rotation. Retain the same key,
request body, account, OAuth client, and endpoint after a timeout. A matching
replay returns the original resource's current representation without repeating
the mutation. Configuration idempotency headers do not apply to operation or
review endpoints.

| Status | Meaning |
| --- | --- |
| `400` | Invalid request or malformed/missing required idempotency key or malformed `If-Match`. |
| `401` / `403` | Authentication, active-user, token-scope, or RBAC requirement failed. |
| `404` | Requested resource was not found. |
| `409` | Stale configuration version, guarded deletion, conflicting idempotent request, or request still in progress. Refresh and review before changing the request. |
| `410` | The resource associated with an idempotent replay was deleted. |
| `422` | Resource validation or canonical operation/review contract rejected the request. |
| `428` | Required `If-Match` was omitted. |
| `503` | Idempotency receipt storage is unavailable; retain the key and request for retry. |

## Exact membership and binding review

List current memberships with
`GET /ansible-memberships?controller_id={uuid}&inventory_id={awx-id}`. Review the
source tuple and displayed link evidence. To approve one proposal, send
`POST /ansible-memberships/{id}/approve` with exactly `controller_id`,
`inventory_id`, `awx_host_id`, `canonical_device_uid`, `source_generation`,
`source_fingerprint`, and `link_evidence_digest` from that observation.
`source_generation` is returned as a decimal string; preserve it as a string
to avoid losing signed 64-bit precision. Use the canonical positive decimal form
without signs, whitespace, or leading zeros, up to `9223372036854775807`.
Approval compares the exact current
proposal and freshly checks the reviewer's authority. A changed proposal
requires another review.

Each membership reports `quarantine_reason` and `quarantined_at`. They are null
unless `link_disposition` is `quarantined`. The reason names the rule that
quarantined it:

| `quarantine_reason` | Meaning |
| --- | --- |
| `ambiguous_device_match` | More than one device carries the AWX source tuple. |
| `approved_device_changed` | An approved link now matches exactly one different device. |
| `approved_link_lost_match` | An approved link now matches no device. |
| `approved_membership_not_current` | An approved membership expired (absent from a complete sync) and was seen again; its approval does not carry across the gap. |
| `canonical_device_deleted` | The approved link's device was deleted or its identity purged. |
| `predates_reason_recording` | Quarantined before reasons were recorded; the cause is unknown and `quarantined_at` is null. |

Synchronization never clears a quarantine, and the row keeps the reason and
time it entered with; `link_evidence` shows the current matches. The only exit
is a release: send `POST /ansible-memberships/{id}/release` with exactly
`controller_id`, `inventory_id`, `awx_host_id`, `source_generation`,
`source_fingerprint`, and `link_evidence_digest` of the quarantined membership.
The same human-principal and fresh `ansible.controllers.manage` checks as
approval apply. ServiceRadar re-evaluates the AWX source tuple against current
device inventory:

| Devices that match now | Result |
| --- | --- |
| Exactly one | The membership becomes `proposed` for that device with fresh evidence. Approve it as above before it can launch. |
| None | The membership becomes `unlinked`; a later sync proposes a device when one matches. |
| More than one | `422` with `"error": "membership_link_ambiguous"` and `matching_device_uids`; the membership stays quarantined. Resolve the duplicate devices first. |

A release never approves a membership. It is refused with
`membership_not_quarantined` for a membership in any other state, with
`membership_not_current` for an expired one, and with
`membership_evidence_changed` when the generation, fingerprint, or evidence
digest no longer match. Each successful release is recorded with the
releasing user, the time, the prior reason and evidence, and the result. After
a release the membership follows normal synchronization again, so the same
conditions can quarantine it again with a new reason.

A membership quarantine concerns one AWX host's link to one device. It is
separate from a device's target hold after a failed mutation: releasing one
does not clear the other.

The membership's generation identifies the source observation that last changed
its execution authority. An unchanged sync refreshes its last-seen time without
invalidating an approved membership or an active operation. ServiceRadar tracks
the latest accepted observation separately to reject older or conflicting
snapshots before they can overwrite device or membership state. Changes to the
target identity, address, enabled/current state, or linkage evidence still
invalidate the previous authority.

Time-limited template binding review has two phases:

1. `POST /ansible-template-bindings/prepare` with `controller_id`, `template_id`,
   `project_id`, `inventory_id`, `credential_ids`, `execution_environment_id`,
   `membership_ids`, `machine_credential_id`, `content_sha256`, and
   `review_ticket`. Optional fields are `input_schema`, `input_classifications`,
   and `approval_ttl_seconds` (see [binding lifetime and extended permissions](./ansible.md#binding-lifetime)).
   Memberships must be approved, current, enabled, unique, linked to live
   devices and belong to that controller and inventory.
2. Inspect the returned `review` and `review_digest`. Each entry in
   `review.selected_memberships` contains `membership_id`, `awx_host_id` and
   `host_name` from the membership record read during preparation. The review
   digest covers these entries. Submit the same request to
   `POST /ansible-template-bindings`, adding `expected_review_digest`. The
   service repeats brokered AWX reads and requires the review digest to match
   before creating the approved version. It does not accept a caller-supplied
   replacement snapshot.

List versions with
`GET /ansible-template-bindings?controller_id={uuid}&job_template_id={awx-id}`.
Revoke the current version with `POST /ansible-template-bindings/{id}/revoke` and an empty
JSON object. If another reviewer replaced the version, reload the history
and review the current version before retrying.

### Linux package maintenance review

For [standing approval](./ansible.md#approve-linux-package-maintenance-once),
use the same human reviewer for both requests.

1. Send only `playbook_ids` to `POST /ansible-template-bindings/maintenance/prepare`.
   Use distinct ServiceRadar catalog playbook UUIDs. Inspect each entry in
   `sites` for the inventory, template, devices, credential, account, revision
   and execution image.
2. Send the same `playbook_ids` and the returned `review_digest` as
   `expected_review_digest` to `POST /ansible-template-bindings/maintenance`.
   The service repeats the AWX reads. Success returns HTTP 201 with
   `binding_ids` for all approved versions. If the review changed, no versions
   are saved. Prepare again and inspect the new evidence before retrying.

## Prepare, launch, and observe operations

To resolve device UIDs, use `GET /ansible-groups/{id}` for a group subtree or
`POST /ansible-agent-targets` with an `agent_uids` array for reciprocal agent
links. Both return `device_uids`. Review the complete selection of distinct
live devices in one approved controller inventory. Binding review accepts
fewer memberships per request than operation preparation accepts devices.
See `AnsibleBindingPrepare.membership_ids` and `AnsibleOperationPrepare.device_uids`
in `GET /api/admin/openapi` for the respective limits.

`POST /ansible-operations/prepare` accepts only `device_uids` and `playbook_id`.
It resolves the approved membership/binding and returns allowed modes and
input definitions. Preparation does not launch a job. Pass the returned
`target_review` as an optional field on submission to reject changes to the
binding or host endpoints since preparation. The CLI supplies it automatically.

Use the same selection with reviewed inputs in `POST /ansible-operations`:

```json
{
  "device_uids": ["sr:44444444-5555-4666-8777-888888888888"],
  "playbook_id": "55555555-6666-4777-8888-999999999999",
  "inputs": {},
  "mode": "check"
}
```

These identifiers are synthetic. `mode` is `run` or `check`, subject to the
reviewed binding. Launch repeats canonical authorization and live preflight;
the API does not accept raw AWX limits, templates, credentials, or arbitrary
extra variables as launch authority. A `202` response contains the persisted
operation bundle, not a successful job result. Observe it through
`GET /ansible-operations/{id}` or list operations with `GET /ansible-operations`
and an optional `state` filter.

`POST /ansible-operations/{id}/cancel` currently returns **501** with
`cancellation_not_implemented` after authorization (`ansible.runs.cancel`);
it does not cancel an AWX job. This page describes the implemented API
contract, not verification against a live deployment or database.

## Weekly delegations

1. Check the [weekly maintenance requirements](./ansible.md#7-weekly-group-maintenance).
   Send `playbook_id`, `group_id` and `weekly` (for example, `Sun@03:00` UTC)
   to `POST /ansible-weekly/prepare`.
2. Review the exact targets, binding and next slot. Send the same fields plus
   the returned `confirmation` to `POST /ansible-weekly`. A successful response
   includes the delegation ID, next slot and expiry.
3. List your delegations with `GET /ansible-weekly` or revoke one with
   `DELETE /ansible-weekly/{id}`.
