---
title: Ansible Integration
---

# Ansible Integration

Install the signed `awx` WASM plugin on a ServiceRadar agent that can reach your AWX or Ansible Automation Platform (AAP) controller. A standard ServiceRadar installation already includes the database setup. Enabling Ansible requires no separate database commands.

## Quick start

1. [Import the signed plugin packages](#deploy-the-awx-wasm-plugin) (`awx` and `awx-inventory-sync`) and assign the **AWX / AAP Bridge** (`awx`) to an agent that can reach AWX. One agent with access to AWX can serve many managed hosts. Do not assign inventory sync yourself.
2. [Store the AWX tokens](#1-store-purpose-scoped-awx-api-tokens-in-the-credential-broker) and [register the controller](#2-register-an-awx-controller). Registration creates the scheduled inventory-sync assignment on the controller's agent. Check controller health and wait for the inventory and template catalog to sync.
3. [Verify the device-to-host mapping](#5-approve-awx-memberships) and [approve the template](#6-review-template-bindings). These are separate decisions about where a job may run and what it can execute.
4. Dry-run on one known host first if the template supports check mode. The [UI launch flow](#launch-against-a-single-device) always runs in `run` mode and applies changes, so submit the dry run through the [operations API](./ansible-provisioning-api.md#prepare-launch-and-observe-operations) with `"mode": "check"`. Inspect the operation and AWX recap before running changes or adding hosts.

- [Architecture](#architecture)
- [Deployment](#deployment)
- [Operator guide](#operator-guide) — registering controllers and repositories, approving memberships, reviewing bindings
- [User guide](#user-guide) — launching playbooks and inspecting operations
- [Deployment settings](#optional-deployment-settings) and [per-resource overrides](#configuration-reference)
- [RBAC reference](#rbac-reference) — the ten `ansible.*` permission keys
- [Troubleshooting](#troubleshooting)
- [v1 limitations](#v1-limitations)

## Architecture

```mermaid
flowchart TB
  subgraph sr["ServiceRadar"]
    operator["Signed-in operator"] -->|Review and launch| core["API and core<br/>RBAC, approvals and operations"]
    core -->|Scoped command| gateway["Agent gateway"]
    gateway -->|Inventory and job results| core
  end
  subgraph site["Managed network"]
    agent["ServiceRadar agent<br/>awx WASM plugin"] -->|HTTPS with scoped grant| awx["AWX or AAP"]
    awx -->|Job status and inventory| agent
    awx -->|Execution environment| hosts["Selected hosts"]
  end
  gateway <-->|Control stream| agent
```

The agent needs network access to AWX. The AWX execution environment needs its own path to the managed hosts. A healthy controller connection verifies only the first path. For example, a Linux job can still time out if its execution environment cannot reach the host over SSH.

**Two execution patterns** in the plugin:

| Entrypoint | Mode | Purpose |
|---|---|---|
| `run_check` | On-demand via `CommandRequest` | AWX health, catalog, launch, status, and cancellation verbs |
| `inventory_sync` | Scheduled assignment | Walks AWX inventories and emits a `DeviceDiscovery` aggregate via the same pipeline `proxmox-inventory` uses. See [inventory admission](#4-watch-inventory-flow-in-automatically). |

**Two playbook sources**, both surfaced as `Playbook` rows with a `source_type` discriminator:

- `:git` — registered git repositories; cloned + parsed by `GitCatalogSyncWorker` for catalog discovery and review. Git-sourced rows are not selectable in the hardened launch UI.
- `:awx` — AWX Job Templates auto-mirrored by `AwxCatalogSyncWorker`. A parse-valid row is eligible for hardened launch only when its current template binding is approved and passes live preflight.

A single playbook can appear via both sources; both source types coexist in the catalog UI.

## Deployment

### Prerequisites

- An AWX or AAP instance reachable from at least one ServiceRadar agent.
- Purpose-scoped AWX OAuth2 tokens: a read-only sync principal and an execution principal limited to the exact inventories, templates, and machine credentials ServiceRadar may use. Callback-enabled playbooks additionally need the reviewed callback credential lifecycle described below.
- A ServiceRadar agent registered to the gateway that can reach the AWX controller (typical: same Kubernetes cluster, same VPC, same VLAN).

### Deploy the `awx` WASM plugin

The AWX integration runs as a WASM plugin that exposes two manifests:

- **AWX / AAP Bridge** (`awx`) runs `run_check` on demand for AWX API calls.
- **AWX Inventory Sync** (`awx-inventory-sync`) runs `inventory_sync` on a schedule to discover devices.

ServiceRadar ships the `awx` plugin as a signed, ready-to-import package. Import
it through ServiceRadar's plugin staging flow — the platform requires cosign
verification against the release key for plugin imports; see the [WASM Plugins](./wasm-plugins.md)
guide for the publishing flow. Import both manifests, then assign the **AWX / AAP
Bridge** (`awx`) to the agent(s) that reach your AWX network. Do not assign
**AWX Inventory Sync** manually: registering a controller creates one
`awx-inventory-sync` assignment per controller agent, carrying every controller
that agent reaches, and ServiceRadar disables manual duplicates. That generated
`inventory_sync` assignment [syncs AWX memberships](#4-watch-inventory-flow-in-automatically).
A complete sync can retire missing memberships. See the
[DIRE identity model](./dire-identity-model.md) for when a device loses its AWX source.

When several `awx` assignments coexist on the agent, `AwxClient` selects the
command assignment in this order: the sole enabled `awx` assignment, a unique
credential-rule-owned assignment whose rule references the dispatch secret,
then a unique assignment whose `base_url` (including entries in `controllers`)
matches the controller URL after trimming whitespace and a trailing slash.
The `serviceradar.awx_command.v1` payload carries the selected
`plugin_assignment_id`. An agent that supports this field executes only that
assignment and fails if it cannot find a matching runner for the `awx` plugin;
it does not fall back to a sibling with different permissions or allowed domains.
If core cannot identify an assignment, it omits the field and the agent retains
the legacy plugin-ID lookup. Older cores and agents retain that legacy routing.

If you are authoring or customizing WASM plugins, see the developer portal at
[developer.serviceradar.cloud](https://developer.serviceradar.cloud) for the
plugin SDK, build toolchain, and publishing workflow.

### Optional deployment settings

ServiceRadar exposes the operator-tunable knobs as env vars surfaced in both `docker-compose.yml` and the Helm chart values (`helm show values oci://ghcr.io/carverauto/charts/serviceradar --version <chart-version>`). The defaults are conservative; tune only when needed.

| Env var | Default | What it does |
|---|---|---|
| `AWX_CONTROLLER_HEALTH_INTERVAL_SECONDS` | `30` | `ControllerHealthWorker` cadence (one `awx.ping` per registered controller). |
| `ANSIBLE_CATALOG_BASE_DIR` | `/var/lib/serviceradar/ansible_catalog` (Helm and Compose) | Base directory for `GitCatalogSyncWorker` repo clones. The Helm chart mounts a writable `emptyDir` here; clones are recreated after pod replacement, while catalog metadata remains in CNPG. |

Core images include Git for catalog synchronization. Catalog sync ignores
system Git configuration. If you build a custom image, settings such as a proxy
or CA configured only in `/etc/gitconfig` will not apply. The Helm chart also mounts
a writable `/tmp` for Git and other temporary files.

Set `ANSIBLE_CATALOG_BASE_DIR` to a non-empty path writable by core. It populates
the `:serviceradar_core` application setting `:ansible_catalog_base_dir`; a
configured cache bypasses system temporary-directory lookup during sync. Without
that setting, the worker uses `serviceradar_ansible_catalog` in the system
temporary directory, and a sync that finds no writable temporary directory is
recorded as failed. Runtime configuration computes no fallback, so loading
configuration (for example in the migrations Job) never needs a writable
temporary directory.

In Helm, these live under `core.ansible.*`:

```yaml
core:
  ansible:
    controllerHealthIntervalSeconds: 30
    catalogBaseDir: "/var/lib/serviceradar/ansible_catalog"
```

## Operator guide

### Approve Linux package maintenance once

Set `SERVICERADAR_ANSIBLE_MAINTENANCE=true` on the web and execution services.
Use the updated AWX agent plugin and refresh the catalog, including existing
templates, so ServiceRadar can locate the machine credential and execution
environment. Keep TLS verification enabled for the AWX connection.

The pilot accepts only `upgrade-linux-packages.yml` from the pinned
[Linux package release](https://github.com/carverauto/serviceradar-ansible/pull/16)
with its reviewed execution image. The template must support check and run
modes, use one SSH credential with a username, and have no default variables.
Its survey must contain only the two ServiceRadar dispatch markers.

1. Open **Settings -> Ansible -> Template bindings** and select a controller.
   Under **Upgrade Linux packages**, choose one named template per inventory
   for up to ten inventories.
2. Select **Review setup**. Expand each device count and check the hostnames,
   IP addresses, revision and execution image. Check the SSH username AWX
   reports for each machine credential. Each inventory must have 1 to 100
   active devices with approved, enabled mappings and literal IP addresses.
3. Select **Approve once**. ServiceRadar checks AWX again and replaces the
   selected templates' current approvals with audited versions, all or none.
   If verification fails, review the selection again. Approval starts no jobs
   and grants no additional launch permissions.

History shows **Until revoked** for standing approvals. Use **Revoke** on
the current version to withdraw one. Other time-limited approvals retain
their expiry. Disabling the pilot blocks new maintenance approvals and use
of standing approvals while preserving history and holds.

Authorized operators can check or install updates on a subset of approved
devices without rebooting them.
Launch and dispatch recheck the reviewer's permissions and approved device
scope. Changes to eligible devices, addresses, inventory groups or verified
configuration require a new review. Each execution still needs short-lived
grants.

See the provisioning API for [reviewer permissions](./ansible-provisioning-api.md#authentication-and-permissions)
and [maintenance review requests](./ansible-provisioning-api.md#linux-package-maintenance-review).

> For the manual setup steps below, this guide assumes `ansible.controllers.manage` + `ansible.repositories.manage` + `settings.credentials.manage`. Admins have these by default; see [RBAC reference](#rbac-reference) for the full set.

### 1. Store purpose-scoped AWX API tokens in the credential broker

The Ansible integration never passes a plaintext AWX token to a playbook. Each AWX REST command carries a short-lived credential-broker grant referencing the one stored secret selected for that command's purpose, and the selected edge agent resolves it only at the AWX HTTP boundary.

AWX is a **credential-only** provider: its descriptor sets `supports_rules: false`,
so an AWX token is a credential bound to an Ansible Controller record, not a
credential rule. AWX will not appear in the **New Rule** dropdown, and the AWX
bridge does not read one. See
[Credential Management](./credentials.md) for the general model.

In the ServiceRadar web UI, go to **Settings -> System -> Security -> Credentials and Rules**
(`/settings/networks/credentials`), click **New Credential**, pick
`AWX / AAP - API token`, and create:

1. A sync credential (for example `awx-prod-sync`) for an AWX principal with OAuth `read` and only the organization/inventory/project/template read roles needed for health, catalog, and inventory discovery.
2. An execution credential (for example `awx-prod-exec`) for a non-superuser AWX principal with only the exact AWX resource reads needed by live launch preflight (the reviewed template, survey, **project `Read`**, inventory, selected hosts, credentials, and execution environment), plus OAuth `write`, exact inventory `Use`, template `Execute`, machine-credential `Use`, and job lifecycle read/cancel roles. Template `Execute` alone does **not** grant `GET /api/v2/projects/<id>/`; without explicit project `Read`, live preflight fails closed on project revision drift checks. It does not need Project Admin, Inventory Admin, Job Template Admin, Ad Hoc, or organization-wide Credential Admin.
3. For callback-enabled playbooks, a callback credential. The currently supported least-privilege deployment deliberately reuses the execution credential and grants that principal Credential Admin only in a dedicated empty AWX organization such as `ServiceRadar Ephemeral`. Configure the reviewed callback credential organization ID to that empty organization. Never grant the principal Credential Admin in an organization that contains operator or machine credentials.

Save each credential. You will select it by name when registering the controller. ServiceRadar supports distinct execution and callback references, but a deployment using distinct AWX users must first prove that the execution principal has `Use` on each dynamically created callback credential; selecting a different secret does not add or bypass AWX permissions.

> The credential broker, not a playbook, handles AWX token plaintext. SSH keys, become passwords, and vault passwords stay in AWX's credential vault. Controller tokens are encrypted at rest and are never supplied as playbook inputs, inventory variables, or managed-host files.

Each short-lived controller-token grant is also pinned to the normalized AWX origin's one host and effective port plus the exact method and endpoint(s) required by that verb. ServiceRadar has no catch-all `/api/v2/` grant. Invalid controller URLs or verb arguments fail before a grant is issued or a command is dispatched, and the edge HTTP boundary never follows a redirect while carrying an AWX bearer.

### 2. Register an AWX controller

Navigate to **Settings → Ansible → Controllers** and click **+ Add controller**. Fill in:

| Field | Notes |
|---|---|
| Name | Operator-facing label, unique. Used in run logs, OCSF events, audit trails. |
| Agent ID | The ServiceRadar agent that reaches this AWX. It needs the AWX / AAP Bridge assignment; saving the controller adds its inventory-sync assignment. |
| Description | Optional. |
| Base URL | `https://awx.internal.example.com` — must include scheme. |
| Sync credential | Required. It can be replaced later but not cleared. Used only by `awx.ping`, catalog/list/fetch reads, and scheduled inventory discovery. A pasted token on this form creates a sync-only encrypted secret. |
| Execution credential | Required before launching or observing jobs. Used only for launch, job/event/host-summary reads, recent-job reconciliation, cancellation, and the strict review-time lookup that pins this execution principal's numeric AWX user ID. That lookup is limited to `GET /api/v2/me/`. There is no fallback to the sync credential. |
| Callback credential lifecycle | Required only for callback-enabled playbooks. Used only to create/fetch/delete the reviewed ephemeral custom credential. It may explicitly select the execution secret; there is no automatic fallback. |
| Inventory sync (s) | Plugin-side cadence for `inventory_sync`. Default 300. |
| Catalog sync (s) | `AwxCatalogSyncWorker` cadence (mirrors AWX templates as `:awx`-sourced playbooks). Default 600. |

Save. Within `AWX_CONTROLLER_HEALTH_INTERVAL_SECONDS` (default 30), `ControllerHealthWorker` dispatches `awx.ping`. On success, `EventIngestor` writes `last_health_at` and sets the controller status to `:ok`. Refresh the row.

That successful ping also records API token expiry on the credentials bound to the controller. The sync credential's `next_rotation_due_at` is the ping's `token_expires_at` when the controller sends one. With no explicit expiry, the due time is `last_rotated_at` plus the access-token lifetime on the ping, or 90 days after `last_rotated_at` when the ping omits a lifetime. A due time already stored on the sync credential stays in place when a later ping has neither an explicit expiry nor a lifetime. Execution and callback credentials on the same controller take `last_rotated_at` plus the ping's access-token lifetime, or plus 90 days, and keep a stored due time when the ping has no lifetime. Pasting a token on this form sets the 90-day due time when the secret is created. Inside the default 14-day lead before the due time, the credential's rotation state becomes `rotation_due`, and the controllers table shows a Rotation due badge beside the health status. A ping that AWX rejects with HTTP 401 or 403 sets the controller to `:auth_failed` and leaves the stored due time unchanged. See [Status flips to `:auth_failed`](#status-flips-to-auth_failed).

When upgrading a controller created before the purpose split, the migration copies its previous single secret reference into all three purpose fields. This preserves exactly the access the controller already had; it does not grant any new AWX role. Rotate the three fields to the least-privilege principals above, verify two sync cycles plus one exact canary run and callback cleanup, wait for in-flight commands and the five-minute broker-grant TTL, then revoke the superseded AWX token.

During the one-release rolling upgrade, the deprecated `credential_secret_id` keeps a copy of the sync credential for older pods. If the sync field is empty, only sync can use that copy. Execution and callback never fall back to it.

Saving in Settings with credential management permission writes the selected sync credential to both fields, even if they previously differed. Without that permission, saving an unchanged selection submits neither field. See [AWX / AAP](./credentials.md#awx--aap) for the permission rules and [the provisioning API](./ansible-provisioning-api.md#configuration-lifecycle) for API and Terraform updates.

New or changed selections must be AWX credentials. Saving the current sync credential skips this check for both sync fields. Selecting that same credential for execution or callback still triggers the check.

If the status stays `:unknown` past two health intervals, see [Troubleshooting](#troubleshooting).

### 2a. Live AWX preflight and callback enablement runbook

ServiceRadar treats the reviewed AWX binding as a security boundary. A mutable
launch must first obtain a redacted live preflight through the controller's
assigned edge agent, compare it with the approved binding, then persist only
the resulting identifiers and digests before `awx.launch_job` is allowed.

Use this procedure for a new controller, an AWX change, or a callback rollout:

1. Keep `automationCallbacks.enabled: false`. Confirm the controller is healthy
   and the on-demand `awx` plugin (not only `awx-inventory-sync`) is assigned to
   its selected edge agent.
2. Give the ServiceRadar runner machine principal only the resource reads and
   `Use`/`Execute` roles listed above. Explicitly grant **project `Read`** on
   each reviewed project (demo canary: project `serviceradar-ansible-canary`).
   Verify with the runner principal: template/survey/inventory/host/credential
   GET succeed, project GET succeeds, template PATCH is denied. Prefer denying
   direct `POST .../launch/` outside ServiceRadar where AWX policy allows; if
   template Execute remains required for `awx.launch_job`, keep operator AWX
   UI access off that principal. If callbacks are required, grant Credential
   Admin only in a dedicated empty callback organization such as
   `ServiceRadar Ephemeral`; never in an organization that contains production
   credentials. Operators must launch through ServiceRadar so its RBAC,
   preflight evidence, and audit trail cannot be bypassed.
3. Create or renew the approved binding through the binding-review workflow
   (**Settings → Ansible → Template bindings**, see
   [Review template bindings](#6-review-template-bindings)) with a complete
   secret-free reviewed launch snapshot. A digest-only binding from
   an earlier release is intentionally non-launchable. Do not patch a reviewed
   binding in place.
4. If ServiceRadar reports template/project, credential, execution-environment,
   survey, prompt, or target-membership drift, leave the binding blocked. Review
   the AWX change, then create a new binding version with a fresh canonical
   snapshot and approval. Never accept the live values automatically.
5. Run one narrowly scoped, ServiceRadar-initiated canary against a reviewed
   non-production target. Confirm it creates one read-only preflight command,
   retains redacted preflight evidence and the immutable launch snapshot, and
   dispatches exactly one matching AWX job. Repeat the canary for the callback
   path only after the non-callback preflight canary succeeds.
6. Only then enable `automationCallbacks.enabled` in the intended Helm overlay
   and deploy it through the normal reviewed release path. To roll back, set it
   to `false` and redeploy/sync the overlay; this removes callback issuance
   without deleting the immutable evidence needed for investigation.

The brief interval between a live AWX read and AWX launch cannot be made
cross-system atomic. The runner's least-privilege role, immediate launch after
preflight, and the no-direct-launch restriction are therefore required parts of
the control, not optional hardening.

### 3. Register a git playbook repository (optional)

Navigate to **Settings → Ansible → Repositories** and click **+ Add repository**. Fill in:

| Field | Notes |
|---|---|
| Name | Unique. |
| Ref | See the [Git source rules](./ansible-provisioning-api.md#configuration-lifecycle) for accepted names and defaults. |
| Description | Optional. |
| Git URL | Enter the public HTTPS clone URL. |
| Deploy token secret ID | Leave blank. |
| Sync interval (s) | `GitCatalogSyncWorker` cadence. Min 60s; default 600s. |

At sync time, `GitCatalogSyncWorker` clones or refreshes the repository in `$ANSIBLE_CATALOG_BASE_DIR/<repository_id>/` and scans non-hidden directories for non-hidden `.yml` and `.yaml` files. The exact repository-relative path identifies each Git catalog row. The first play must be a mapping. Its fields supply the metadata, and the catalog ignores nulls, lists and mappings in the tag list.

The worker reads only regular files inside the clone. It never follows symbolic links, so use the playbook's real path. If Git tracks a link, the worker checks for existing catalog entries at or below that path. It clears their playbook metadata and records the link as an error. If it cannot read the stored entries, the sync fails before importing any files.

The worker checks file size before decoding YAML.

- **Size**: a file over 1 MiB is skipped without being decoded. The reason is `file is larger than 1 MiB`.
- **Decoding**: a file within the size limit is skipped when decoding it takes more than 15 seconds, exceeds the decoder's heap limit or produces more than 4 MiB of decoded data. All three give the reason `the YAML does not decode within the memory, time and size limits`. Decoding time depends on how the YAML is written and how busy core is, not only on the file's size. A long flow-style document (`[...]` or `{...}`) on a single line can reach 15 seconds at about a tenth of the 1 MiB size limit when core is busy. Write such data in block style, one item per line, or split the file.

For a file found during the scan, a skip or a YAML parse error produces a catalog row with `parse_status: :error` and a diagnostic. The worker continues with the next file. In `synced X of Y playbooks`, Y counts only files found during the scan. X counts those successfully parsed and saved.

The last sync summary groups paths by outcome and gives a reason for each.

- `skipped` includes skipped files, every link Git tracks (even outside the playbook scan), and stored playbooks below linked directories. It also lists tracked regular playbook files the scan could not reach or whose paths contain invalid UTF-8. The worker writes no row for these files. The summary quotes invalid paths in full and writes each invalid byte as `\xHH`. If saving a skipped file's error row fails, the reason ends with `row not written:` and the cause.
- `not recorded` lists files the scan found but could not read and other entries the worker could not save, including rejected blank tags and unsaved parse errors.

Whenever the worker writes no row, any earlier entry keeps its previous content. This includes files removed from the repository unless a tracked link replaces the file or a parent directory.

> Git-sourced rows are catalog metadata only in the current hardened workflow. An `awx_job_template_id` stored on an older git row does not make it launchable and does not confer execution authority. Launches use AWX-sourced rows backed by a current approved template binding.

### 4. Watch inventory flow in automatically

Once the controller is registered, its generated `inventory_sync` assignment runs on the controller's agent. Within `inventory_sync_interval_seconds` you should see devices in your inventory gain `awx` in `discovery_sources`, with the AWX host recorded under `metadata.awx` and `metadata.awx_memberships` (keyed by `<controller_id>:<inventory_id>:<host_id>`). This is driven by:

1. Plugin runs on schedule.
2. Plugin calls AWX inventory API.
3. The plugin includes DNS-only hosts in the `DeviceDiscovery` aggregate (`source: "awx"`). Each host needs a positive host ID and must belong to the inventory being read. The plugin reports it under `awx:v2:<controller>:host:<id>` without hostname-based aliases. This key preserves membership across renames. It does not establish a hardware match.
4. DIRE admits each reported host under its controller-scoped host ID. Without a valid ID, the host needs an admissible MAC or DIRE skips it (`no_identity_evidence`). Core extracts the inventory fields it needs and removes raw host `variables` before storing plugin status.
   - Within the partition, DIRE looks for a single active owner of the scoped ID. Only a shared universally administered unicast MAC can link the host to a different device. A Proxmox guest NIC can supply that match, but a guest claim cannot take over an agent-managed device. When the merge checks pass, merges keep the MAC holder and are audited as `awx_host_network_match` or `awx_proxmox_network_match`.
   - DIRE ignores locally administered MACs. If MAC ownership is ambiguous, a claim or merge is blocked, or different devices claim the same new MAC in one batch, DIRE discards the entire incoming MAC set. A valid scoped ID still admits the host. Without one, an unclaimed admissible MAC can seed a device.
   - Neither a name nor an address links devices. If another active device holds the reported address, DIRE records a conflict and keeps `metadata.awx.ansible_host` without adding the address as an alias. Matching first DNS labels (ignoring case) open an `awx_host_name` review. An address inferred from a guest cannot trigger that review.
5. Admitted devices gain the `awx` discovery source and AWX membership metadata. Each AWX host also becomes a durable membership `(controller, inventory, AWX host ID)` whose link to a device is `proposed` when exactly one device matches, `unlinked` when none does, and `quarantined` when several do or a previously approved link changed, with the reason recorded on the row. Memberships are listed under **Settings → Ansible → Memberships**; see the next step.

When Proxmox later reports a guest, ServiceRadar can attach an existing AWX record to it only if they share a universally administered unicast MAC. A matching name, IP address, or Proxmox node and VMID cannot establish that link.

No manual "mark Ansible-managed" toggle exists — the state is fully derived.

### 5. Approve AWX memberships

A launch only targets a device through an **approved** membership. Inventory sync proposes links; a person approves them.

1. Open **Settings → Ansible → Memberships** (requires `ansible.controllers.manage`; listing also requires `ansible.runs.view`).
2. Pick the controller and AWX inventory. Inventories with pending proposals show how many need review; **Needs review** filters the table to them. **Quarantined** and **Unlinked** filter to those dispositions separately, each with its own count.
3. Each row shows host name, address, AWX host ID, link disposition, the proposed device (linked to its device page), the link evidence kind and match count, and when the host was last seen. A quarantined row also says why it was quarantined and when; a row quarantined before ServiceRadar recorded reasons says the cause and time are unknown.
4. Click **Review** on a proposal. A dialog shows the exact evidence that will be approved: controller, inventory, AWX host ID, device UID, source generation, source fingerprint, and evidence digest. Click **Approve link** to approve it as yourself, or press Escape to close it.
5. If inventory sync changed the proposal after you opened it, the approval is refused and the dialog reloads with the current evidence. Review it again; nothing is approved on your behalf.
6. To approve several proposals at once, tick their checkboxes (the header checkbox selects every approvable row in the current view) and click **Approve selected**. The dialog reloads and lists each membership's current evidence; nothing is submitted until you confirm. ServiceRadar then approves each membership separately with the evidence shown for it and reports each result. A membership whose proposal changed in between is not approved; it stays selected and is shown again with its current evidence for you to confirm. Changing the controller, inventory, or filter clears the selection.

Unlinked, quarantined, disabled, and ambiguous memberships show why they cannot be approved. There is no way to force a link: check the AWX host ID and NIC MACs, or resolve duplicate devices, and let the next sync propose it. A quarantined membership stays quarantined after the fix until someone releases it:

1. Click **Release quarantine** on the quarantined row. A dialog shows the recorded reason and time, the source tuple, and the evidence from the last sync.
2. Click **Release quarantine** in the dialog. ServiceRadar re-checks which devices carry the AWX host now. If exactly one does, the row becomes `proposed` and you approve it with **Review** as usual; the release does not approve it. If none does, the row becomes `unlinked`. If several do, nothing changes and the dialog lists those devices; resolve the duplicates and try again.
3. If the membership changed after you opened the dialog, nothing is released and the dialog shows its current evidence; confirm again only if you still mean to release it.

See [A membership stays `quarantined`](#a-membership-stays-quarantined) for what each reason means.

### 6. Review template bindings

A launch also needs a current approved binding for the AWX job template. Binding review reads existing AWX configuration through the controller's agent; it does not create or change anything in AWX, and it supports non-callback bindings only.

The pilot offers a [standing review for Linux package maintenance](#approve-linux-package-maintenance-once). Use the following steps for a time-limited binding.

1. Open **Settings → Ansible → Template bindings** (requires `ansible.controllers.manage`; listing also requires `ansible.catalog.view`, and choosing memberships requires `ansible.runs.view`).
2. Choose the controller and a job template, or enter its ID. Check the suggested name, project and inventory if the template is in the catalog. Otherwise, verify the ID in AWX. Approval history loads independently of the catalog. **No saved approvals** means the lookup succeeded and found no versions. If the version lookup fails, the history is unknown.
3. Before reviewing, configure the AWX job template for ServiceRadar dispatch. Leave **Prompt on launch** for variables disabled, so AWX rejects arbitrary extra variables. Enable a survey that declares exactly these two reserved fields, which ServiceRadar fills at launch: `serviceradar_dispatch_id` (text, required, minimum and maximum length 36) and `serviceradar_snapshot_digest` (text, required, minimum and maximum length 64). Any other survey field must match the binding's reviewed input schema. Do not declare the reserved names as launch inputs.
4. Click **Review a binding**. Verify the project and inventory, then enter the machine credential ID and execution environment ID. Leave **All credential IDs** blank for the machine credential alone. For multiple credentials, enter every ID, including the machine credential ID, separated by commas. Never enter secrets. Select the relevant approved memberships and set the approval duration. Leave **Optional launch inputs** closed unless the playbook needs them.
5. Enter the review ticket and the SHA-256 of the playbook file at the reviewed Git revision. For example, from the playbook repository run `git show REVISION:path/to/playbook.yml > reviewed-playbook.yml && shasum -a 256 reviewed-playbook.yml`, substituting the pinned commit and file path. If `git show` fails, fix the revision or path; do not hash empty output. Click **Prepare review**. Check the template name and ID in the prepared review against AWX. The name comes from the fresh AWX read and can differ from the catalog suggestion. Verify the selected host names and AWX host IDs. Compare the AWX revision, credentials and supported modes with the intended configuration. Expand the details for inventory groups, prompts, inputs and digests. While AWX is read, a status line below **Prepare review** says so; if preparation fails, the error stays there until you prepare again.
6. A prepared review is **Not saved**. Closing the dialog keeps the review. Use **Show review inline** or **Open review dialog** below **Prepare review** to return to it without reading AWX again. **Discard**, cancelling the form, editing a field or choosing another template drops it. Click **Create approved binding** to save. ServiceRadar repeats the AWX reads and creates the binding only if the result still matches the review digest. A change to a selected host name during inventory sync can change the digest. If the digest differs, ServiceRadar saves nothing and requests a fresh review. Inspect the new review before approving again. If the refresh fails, correct the reported problem and click **Prepare review** again. A saved binding is confirmed above the version table.
7. To withdraw a binding, click **Revoke** on the current version and type its ID to confirm. New launches through that version stop immediately.

The same steps are available to scripts through the [provisioning API](./ansible-provisioning-api.md#exact-membership-and-binding-review); both paths use the same services, permissions, and human-principal requirement.

#### Binding lifetime

Approval defaults to one hour and normally allows 60 to 86400 seconds.
For `upgrade-linux-packages.yml`, you can explicitly request up to 2592000
seconds (30 days) if the template has no inputs or callbacks and its survey
contains only the two required dispatch markers. For approvals longer than
24 hours, both preparation and creation require `ansible.controllers.manage`,
`ansible.schedules.manage` and `ansible.runs.launch`. Each package upgrade
target needs an explicit `ansible_host`.

### 7. Weekly group maintenance

Use the [CLI walkthrough](https://github.com/carverauto/serviceradar/blob/staging/js/cli/README.md#review-and-run-ansible-maintenance)
or the [weekly API](./ansible-provisioning-api.md#weekly-delegations) to review
and confirm a weekly UTC run for a group and all its descendants. Choose a
run-capable playbook with no variables or callback actions. The first slot
must precede binding expiry. Delegation ends at binding expiry or after 90
days, whichever comes first. Legacy cron schedules remain disabled.

Before dispatch, ServiceRadar rechecks the active owner's permissions, exact
group members, approved binding and AWX host identities and addresses. Deleted
or source-retired devices invalidate the selection. A delegation pauses on
drift, lost authority, a missed 15-minute launch window or a previous operation
without confirmed success. Weekly runs of the same playbook cannot overlap on
a shared device, even across groups or owners.

Review the operation history before replacing a paused or stuck delegation.
Resolve the cause, revoke the old delegation and confirm a fresh preview.
Revocation cannot undo a dispatched operation.

## User guide

> Permissions: The row and toolbar **Run playbook** actions and the device detail **Launch Playbook** action require `ansible.runs.launch`. Canonical operation history requires `ansible.runs.view`. The separate provider-neutral **Run Action** control requires `northbound.actions.launch`, and its non-Ansible Action History requires `northbound.actions.view`; those northbound permissions never grant Ansible launch or history.

### Browse the catalog

`/ansible/catalog` shows every Playbook ServiceRadar has discovered, both `:git`- and `:awx`-sourced. Filter by:

- Source (all / git / awx)
- Binding (all / launchable / unbound)
- Free-text on name + description

The binding filter reflects whether a catalog row carries an AWX job-template ID; it is not an authorization decision. Only parse-valid AWX-sourced rows appear in the hardened launch picker, and selection still requires a current approved binding plus exact target-membership resolution.

### Launch against multiple devices

1. On `/devices`, select the checkbox beside each device and choose **Run playbook**. To run on one device, use the play icon beside its name.
2. Review the exact selection and choose a playbook. Each device needs an approved membership for the same controller and inventory. Select individual rows even when a search matches your entire group.
3. Choose **Check** for a dry run when supported. Choose **Run on N devices** to apply changes. Before submitting, verify the count and each device by name or ID.

The Launch page validates the targets:

- Each target needs an [approved AWX membership](#5-approve-awx-memberships) in the selected inventory.
- All devices must point at the same AWX controller. Mixed-controller selections are rejected with a clear error.

The toolbar requires `ansible.runs.launch`. **Run Action** lists provider-neutral, non-Ansible actions only. In the web UI, start Ansible execution through **Run playbook** and its reviewed typed inputs.

### Launch against a single device

On a device detail page, the Ansible panel recognizes [AWX inventory evidence](#4-watch-inventory-flow-in-automatically) such as the `awx` discovery source. It shows **Launch Playbook** if you have `ansible.runs.launch` and the device is not soft-deleted. The button stays disabled until a playbook is available.

Clicking it opens the launch flow with that device pre-filled. Launches from the UI use `run` mode and apply changes; use the [operations API](./ansible-provisioning-api.md#prepare-launch-and-observe-operations) with `"mode": "check"` for a dry run. With `ansible.runs.view`, the same panel also shows recent canonical operation history, with evidence links to `/ansible/operations/:id`; launch-only operators do not receive operation-history links or content.

### The launch form

1. **Selected devices** shows the exact target list. Launch permission alone does not grant access to device names. When a name is unavailable, verify the displayed device ID.
2. **Choose a playbook** lists only parse-valid AWX-sourced catalog rows. Selecting one resolves its current approved binding and the exact durable AWX memberships for every target.
3. **Reviewed inputs**: the form renders only typed, non-secret fields declared by the approved binding. Supported fields are text, textarea, integer, float, single choice, and multiple choice. Password fields, raw JSON/YAML, undeclared names, transport variables, and callback-control fields are never accepted from the browser. A value containing a URL with a username or password (`user@` or `user:password@` before the host) is rejected; supply that credential through a secret input instead.
4. ServiceRadar rechecks permission, membership, approval and AWX settings before dispatch. If the review changes, select the playbook again. After a successful launch, operators with `ansible.runs.view` go to the operation page. Other operators return to `/devices`.

Before saving any execution targets, ServiceRadar checks that each device
is still live, its AWX membership still points to it, and it has no active
target hold. If a [device merge](./dire-identity-model.md#merge-policy-and-stability)
moved a membership, review the surviving device and select it for a new launch.

### Inspect an operation

`/ansible/operations/:id` is the canonical evidence page for a launch. It shows:

- **Immutable operation evidence**: action, initiating principal, request source, mode, target digest, timestamps, and sanitized diagnostics.
- **Controller executions**: current state, controller and inventory scope, job template, project revision, content digest, execution environment, literal host limit, dispatch ID, and controller-local AWX job ID.
- **Exact target tuples**: controller, inventory, AWX host ID, durable membership, canonical device UID, membership generation, host name, address, target state, snapshot digest, and any active safety hold.
- **Scope proof**: whether the returned AWX job, inventory, limit, revision, execution environment, credentials, dispatch markers, and host IDs matched the immutable launch snapshot.

**Device progress** shows the AWX job, mode, recorded status and holds. While an operation is planned, dispatching or running, the page checks access and reloads every 15 seconds. **Refresh** also works on demand. If a device is on hold after an interrupted run, verify its state before retrying.

When AWX confirms a host recap, **Device progress** shows task counts for that device. A missing recap leaves those counts blank. Changed tasks in check mode are predictions.

For the full task stream, select **View live output in AWX**. AWX checks the viewer's own sign-in and job permissions. The link appears once a job ID is available and the deployment has a trusted browser origin for that controller. To configure this optional link, set the Web-NG environment variable `SERVICERADAR_AWX_CONSOLE_ORIGINS` to a JSON map from ServiceRadar controller UUID to public HTTPS console origin, for example `{"4af95a15-7f68-47fe-b4e2-0b6799628ef1":"https://awx.example.org"}`. ServiceRadar keeps the agent endpoint and controller credentials private.

### List operations

`/ansible/operations` is the cross-controller operation index. It is filterable by state (all / planned / dispatching / running / succeeded / failed / canceled / dispatch partial / dispatch ambiguous / cancel failed), capped at the 100 most recent matching operations. Each row links to `/ansible/operations/:id`; **Refresh** reloads the active filter.

### Scheduled operations

For [weekly group maintenance](#7-weekly-group-maintenance), use the latest
`operation_id` from the schedule list to inspect evidence at
`/ansible/operations/:id`.

## Configuration reference

### Per-controller overrides

Stored on each `AnsibleController` row; override the deployment-wide cadence per controller:

| Column | Default | Override |
|---|---|---|
| `inventory_sync_interval_seconds` | 300 | Plugin's `inventory_sync` assignment cadence for this controller. |
| `catalog_sync_interval_seconds` | 600 | `AwxCatalogSyncWorker` cadence for this controller. |

Editable in the Controllers tab.

### Per-repository overrides

| Column | Default | Override |
|---|---|---|
| `sync_interval_seconds` | 600 | `GitCatalogSyncWorker` cadence for this repo. Min 60s. |

## RBAC reference

The ten Ansible permission keys, with the default role assignments:

| Key | Default roles | What it grants |
|---|---|---|
| `ansible.controllers.manage` | `admin` | Register / edit / delete `AnsibleController`. Approve AWX memberships or release them from quarantine, and prepare, create, or revoke template bindings. Required to reach the Controllers, Memberships, and Template bindings tabs. Creating a controller also requires `settings.credentials.manage`. See [credential permissions for token and destination changes](./credentials.md#awx--aap). |
| `ansible.repositories.manage` | `admin` | Register / edit / delete `PlaybookRepository`. Required to reach the Repositories tab. See [credential permissions](./credentials.md#awx--aap) for changes to a repository credential or Git URL. |
| `ansible.catalog.view` | `all` (viewer / helpdesk / operator / admin) | Browse `/ansible/catalog`. List template binding versions. |
| `ansible.runs.view` | `all` | View `/ansible/operations` and `/ansible/operations/:id`. List AWX inventory memberships. The deployed permission key is retained for RBAC compatibility. |
| `ansible.runs.launch` | `operator` / `admin` | Authorize the [device playbook actions](#user-guide) and the canonical Ansible launch flow. It does not authorize provider-neutral **Run Action**. |
| `ansible.runs.cancel` | `operator` / `admin` | Authorize cancellation services. The canonical operation pages are currently read-only. |
| `ansible.schedules.view` | `all` | List your own weekly delegations. |
| `ansible.schedules.manage` | `operator` / `admin` | Revoke your own weekly delegations. Preparing, creating and executing them also require `devices.view` and `ansible.runs.launch`. |
| `ansible.delegations.manage` | `admin` | Manage immutable execution delegations for schedules or operations. This does not make retained schedules executable. |
| `ansible.targets.holds.clear` | `admin` | Reconcile and clear a device-wide Ansible mutation hold using current approval, policy, and recovery evidence. |

These keys map to Ash resources through `ServiceRadarWebNGWeb.Authorization.Permissions`. The launch route uses create authorization on canonical operations. Ansible settings refresh the current user's authority before loading data and before every controller, repository, membership, or binding action, then enforce the permission for that exact resource. Membership approval and binding review additionally require a logged-in human user; the domain services check this and the user's current authority again from storage.

Provider-neutral device/interface actions use separate keys: `northbound.actions.launch` for **Run Action** and `northbound.actions.view` for non-Ansible Action History. Neither key substitutes for `ansible.runs.launch` or `ansible.runs.view`, and stale Ansible northbound rows are excluded from those operator surfaces.

## Troubleshooting

### Controller status stays `:unknown` past two health intervals

Probable causes, in order of likelihood:

1. **Bridge not assigned**. In `/settings/plugins`, check that the controller's agent has the [AWX / AAP Bridge assignment](#deploy-the-awx-wasm-plugin). The health probe sends `awx.ping` through the bridge's on-demand `run_check` entrypoint.
2. **Agent offline**. Check the agent's connection state. The hardened launch path fails closed when it cannot establish the selected edge principal and controller path; controller health calls fail silently. Look for `[info] AWX ControllerHealthWorker: probe not dispatched, agent has no control session` in the core-elx logs; a brief run of these during a gateway roll is expected, and the next probe retries. Any other dispatch failure logs `[warning] AWX ControllerHealthWorker: dispatch failed` with the `controller_id`, `agent_id` and `reason`.
3. **Agent can't reach AWX**. From inside the agent's network namespace, test the exact controller origin with its trusted CA: `curl --cacert /path/to/awx-ca.pem https://<base_url>/api/v2/ping/`. Do not put an AWX bearer on a shell command line or use `-k`; use a credential-safe diagnostic or the ServiceRadar controller health action for authenticated checks.
4. **TLS verification**. The default is to verify. For an AWX certificate issued by a private CA, mount the public PEM bundle on the selected edge agent and add its absolute path to `plugin_http_trusted_ca_files` in `agent.json`. Helm deployments use `agent.pluginHTTPTrustedCAFiles` and trust the ServiceRadar runtime CA in addition to operating-system roots by default. The host-owned transport loads these roots before starting Wasm, never exposes them to the module, and disables outbound plug-in HTTP if a configured path is unreadable, oversized, or contains no certificate. Restart the agent after changing the trust bundle. Do not use `metadata.insecure_skip_verify` for credential-bearing production traffic.

### `AWX configuration invalid: api_token is required (resolved from credential broker grant)`

The AWX package is a command bridge: its token arrives per dispatch, inside that
dispatch's grant. Its assignment params hold no token by design. An assignment
without the `action-only:v1` capability also gets a 60-second periodic runner,
and that scheduled run invokes `run_check` with the assignment's own params,
which can never satisfy the check.

This is not a missing credential, and the repeated failure is cosmetic: dispatched
AWX commands carry their own grant and still work. Judge controller health from
`awx.ping` and from an actual dispatch, not from this result.

`action-only:v1` on the AWX manifest stops that periodic runner. Which release
contains it, how to re-materialise an existing assignment, and whether the
Services page keeps the last failed card are in
[Credential Management](./credentials.md#awx-configuration-invalid-api_token-is-required-resolved-from-credential-broker-grant).

### Status flips to `:auth_failed`

`awx.ping` reads the version from the unauthenticated `GET /api/v2/ping/`, then makes an authenticated `GET /api/v2/me/` with the sync credential. HTTP 401 or 403 from AWX sets `:auth_failed`; network errors and 5xx responses set `:unreachable`. The token is wrong, expired, revoked, or missing scope. Check `Controller.last_health_summary`; it surfaces the operator-safe 401/403 message from the plugin. Save a new value for that credential under **Settings -> System -> Security -> Credentials and Rules** and re-trigger health by editing any field on the controller (re-save trips the health check).

### No playbooks appear in `/ansible/catalog`

- **AWX-sourced**: `AwxCatalogSyncWorker` ticks every 600s by default. The first sync after registering a controller can take that long. Lower `catalog_sync_interval_seconds` on the controller if you want faster turnaround for setup.
- **Git-sourced**: `GitCatalogSyncWorker` ticks every 600s by default. Confirm core has the Git runtime and writable storage described in [Optional deployment settings](#optional-deployment-settings). Look for `[warning] AWX GitCatalogSyncWorker: git sync failed` in logs; the `PlaybookRepository.last_sync_summary` field surfaces the error. For a failed Git command, the summary shows every `fatal:` and `error:` line in the order Git printed them, falling back to the last nonblank line or the command and exit status if Git prints nothing. Before shortening the message, the worker replaces the configured address with `<repository>` when recognized, and the path of the cache directory or its clone with `<cache>`. This includes expanded paths and paths with symbolic links resolved. The rest of the path stays visible, as in `<cache>/.git/index.lock`. It replaces the quoted value after `Invalid proxy URL` or `Unsupported proxy syntax in` with `<proxy>` and the rest of a line after `credential url cannot be parsed:` with `<credentials>`. On every line that holds an `@`, it replaces the text before the last `@` with `<credentials>`, starting at the first place where an address can begin: an opening quote, or a word that holds `://` or an `@`. That also shortens a file name or a mail address with an `@`. If the original line reaches Git's limit of 4095 printed bytes, the worker hides everything from the start of the address or proxy value to the end of the line. On shorter lines, it also hides the rest of the proxy value and any trailing explanation when the text starting at `Unsupported proxy syntax in` reaches libcurl's 255-byte limit. A host that a connection error names stays when an address in the message, the configured address, or the address Git uses for the repository shows it. Any other named host becomes `<host>` if an address in the message holds an `@`, or if the address Git uses differs from the configured one and holds an `@` before the path it keeps from the configured address (the longest shared end that begins with `/`), for example because Git's configuration rewrites the repository's address to one with credentials. The host of the address Git uses is what follows the last `@` in that part. Otherwise that host stays, so a proxy that refuses the connection is named. Messages over 200 characters retain the final 197 characters after a leading `...`, so earlier lines can be missing. If core cannot locate, create or write to the cache directory, the summary gives the reason without the path of that directory. Unexpected records in `ls-remote` or `ls-files` output fail the sync even if Git exits successfully. A repository saved earlier with a Git URL or ref that the form no longer accepts is not fetched, and the summary names the field to correct. Settings submits both fields on every edit, so correct invalid values before saving. If the summary looks stale, check core logs for `sync outcome not recorded`. The worker schedules the next sync before reporting the job failure.

### Devices don't gain the `awx` discovery source

- Check for the [automatically generated inventory-sync assignment](#deploy-the-awx-wasm-plugin) on the controller's agent.
- Confirm the agent can reach AWX (same constraint as health).
- Check `DiscoveryRecord` ingestion in DIRE — the AWX hosts may be matching onto different devices. Look for `awx` in the device's `discovery_sources` set.
- For a missing host, check the [inventory flow](#4-watch-inventory-flow-in-automatically) for plugin reporting and DIRE admission rules, and check the agent logs for `inventory_sync` discovery records. Hosts without a device match appear as `unlinked` memberships under **Settings → Ansible → Memberships**.

### A membership stays `quarantined`

Synchronization quarantines a membership when more than one device carries its AWX host (`ambiguous_device_match`), when an approved link now matches a different device (`approved_device_changed`) or no device (`approved_link_lost_match`), when an approved host returns after dropping out of a complete sync (`approved_membership_not_current`), and when the approved link's device is deleted or purged (`canonical_device_deleted`). The reason and time are stored on the row and returned by the [memberships API](./ansible-provisioning-api.md#exact-membership-and-binding-review). Rows quarantined before reasons were recorded read `predates_reason_recording`: their cause was never stored.

A quarantine never clears by itself, even after the cause is fixed. Fix the cause first (remove duplicate devices, or correct the host in AWX), then release the membership with **Release quarantine** under **Settings → Ansible → Memberships**, or with `POST /api/admin/ansible-memberships/{id}/release`, as a user with `ansible.controllers.manage`. ServiceRadar checks current device inventory: one match makes the membership `proposed`, which you then approve as usual; no match makes it `unlinked`; several matches refuse the release and list the devices. A release never approves a membership.

A membership quarantine is not a target hold. A target hold blocks a device after a failed or unproven mutation and is cleared through its own gate; releasing a membership does not clear it.

### AWX configuration could not be verified

If **Prepare review** fails, check the controller agent and verify the execution account can read the template, project, inventory, credentials and execution environment. Also verify the sync account can read the inventory's groups; binding review lists them with that account. A successful catalog sync cannot establish execution access, because it uses only the sync account. Check the IDs against AWX and prepare the review again.

### Operation stuck in `:planned` or `:dispatching`

Open `/ansible/operations/:id`, refresh it, and inspect the operation and child-execution diagnostics. Common causes are:

1. The agent disconnected during preflight or dispatch.
2. AWX rejected the immutable launch payload or its live resources drifted from the reviewed binding.
3. The `awx.launch_job` command result was lost or could not be correlated. Use the execution's dispatch ID and persisted diagnostics to locate the corresponding `platform.agent_commands` row and inspect its `status` and `failure_reason`.

### Operation remains `:running` after AWX is terminal

Refresh the operation evidence and inspect each child execution's AWX job ID, scope-verification state, and diagnostics. Then inspect the correlated secure fetch/status commands in `platform.agent_commands`. Do not infer success from AWX alone: ServiceRadar keeps an execution non-terminal when it cannot prove that the returned job and hosts match the immutable scope.

Existing child jobs can still be observed and reconciled after the launch
preflight expires. Continuation verifies the persisted immutable evidence and
controller/edge boundary; it does not authorize another launch. A changed
controller or dispatch principal can therefore block recovery even when the
AWX job is terminal.

### `AWX request failed: HTTP 401` / `HTTP 403` on launch

The plugin reports a failed controller request by its class only: the HTTP status for a non-2xx response, or `denied by agent egress or credential policy`, `timeout`, `response too large` or `transport error` when the request never got a response. Response bodies are never included. For a 401 or 403, either:

- The execution token expired — rotate its NetworkCredentialSecret.
- The execution principal lacks exact inventory `Use`, template `Execute`, machine-credential `Use`, or generated callback-credential `Use`. Add only the missing object role; do not replace it with an admin/superuser token.
- Callback credential creation/deletion failed because its principal lacks Credential Admin in the dedicated empty callback organization, or because the configured organization ID names another organization. Do not solve this by granting Credential Admin in the organization that holds production credentials.

### Operation RBAC questions

If a user has `ansible.runs.launch` but cannot use the launch workflow or its result page:

- `ansible.runs.launch` authorizes the launch resolver's narrow reads of launchable playbooks, the current approved binding, and current target memberships; it does not grant the general catalog or operation-history pages.
- The web form requires `ansible.runs.view` only for the post-launch operation page. For CLI and API submission, check the [API permissions](./ansible-provisioning-api.md#authentication-and-permissions).
- The launch route and its events authorize creation of a canonical `AutomationOperation`; Ansible settings additionally refresh and enforce the exact controller or repository permission for every action. Check `ServiceRadarWebNGWeb.Authorization.Permissions` when a deployed key does not produce the expected resource authority.

## v1 limitations

These are documented constraints, not bugs. Each is tracked for a future v2:

- **AWX-sourced execution only.** The hardened launch picker accepts only AWX-sourced catalog rows with a current approved binding. Git-sourced rows remain searchable catalog metadata, even when an older row carries an AWX template ID. Direct `ansible-playbook` execution by a ServiceRadar agent is reserved for a follow-up.
- **Git repository access.** See the supported URL and credential constraints in the [provisioning API](./ansible-provisioning-api.md#configuration-lifecycle).
- **Multi-device UI launches require a single controller.** AWX uses `limit:` to scope to specific hosts; mixed-controller selections are rejected at submit time. Multi-controller fan-out is a v2 design question.
