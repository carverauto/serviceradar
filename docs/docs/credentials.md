---
title: Credential Management
---

# Credential Management

Every integration credential ServiceRadar holds lives in the database, encrypted,
and reaches a plugin only as a short-lived scoped grant. Manage credentials in
**Settings -> System -> Security -> Credentials and Rules** (`/settings/networks/credentials`),
under **System -> Security -> Credentials**. Managing anything on that page requires the
`settings.credentials.manage` permission.

No integration credential is read from an environment variable, a Kubernetes
Secret, or a config file. The one remaining exception is the agent's SNMP file
path, documented under [SNMP](#snmp).

:::note Not everything on this page has shipped yet
The current release is **1.4.49**. Four mechanisms described below are merged
work that has not appeared in a release yet, and each one is marked in place
with a `:::caution` box:

- the TLS Policy control rendering for UniFi Protect and Axis
  ([TLS policy](#tls-policy))
- `ca_bundle_pem` and `server_cert_fingerprint` on a credential rule
  ([CA trust material](#ca-trust-material))
- the `netbox` credential profile and its `inventory_sync` purpose
  ([NetBox](#netbox))
- retirement of Services cards for action-only packages that do not ingest
  action results
  ([AWX api_token is required](#awx-configuration-invalid-api_token-is-required-resolved-from-credential-broker-grant))

Two mechanisms this page originally listed as unreleased have shipped since, in
**1.4.48**: `allowed_networks` on the UniFi Protect, Axis, OpenText and AWX
plugin manifests
([0 cameras, 0 streams](#unifi-protect-reports-0-cameras-0-streams)), and
`action-only:v1` on the AWX manifest
([AWX api_token is required](#awx-configuration-invalid-api_token-is-required-resolved-from-credential-broker-grant)).

Replace `<first-release>` in the remaining boxes with the version that ships
them once it is cut. If you are reading this on a deployment running 1.4.49 or
earlier, the behaviour described in a marked box is not present and the
workaround in that box is the current answer.
:::

## Two objects: the credential and the rule

The page holds two different things, and most confusion comes from treating them
as one.

| | What it is | What it decides |
| --- | --- | --- |
| **Credential** (`network_credential_secrets`) | The material: an API token, a password, an SSH private key. Encrypted at rest; the secret half is never rendered back. | Nothing. It is inert until a rule or a form binds it. |
| **Rule** (`network_credential_rules`) | A binding: this credential, for this provider and purpose, against these targets, delivered to this edge scope. | Which agent may use it, against which devices, over what transport. |

A credential can be `internal_encrypted` (ServiceRadar holds the ciphertext,
the default) or an `external_reference` (ServiceRadar holds a pointer into an
external secret provider and resolves it at use time). Both look the same to a
rule.

This external-reference foundation does not imply Delinea support or public
provider/reference CRUD. The broker includes OpenBao and a Vault alias; Delinea
remains an unimplemented adapter placeholder. The current Terraform and public
credential creation surface accepts internal encrypted material only. See
[Declarative environments](./declarative-environments.md#future-delinea-secret-server-integration)
for the proposed runtime integration and the separate runner credential handoff.

Not every provider takes a rule. A provider's descriptor declares
`supports_rules`, and several providers on this page are credential-only:

| Provider | Rule? | Where the credential is bound instead |
| --- | --- | --- |
| Proxmox, UniFi Protect, Axis, OpenText | Yes | The rule itself |
| UniFi Network | Yes | A Mapper discovery job can also select a credential directly. See [UniFi Network](#unifi-network). |
| NetBox | Yes, from `<first-release>` | The rule itself. Through 1.4.49 there is no `netbox` provider on this page and the token is a plugin assignment parameter -- see [NetBox](#netbox) |
| AWX / AAP | No | **Settings -> Ansible -> Controllers**, per controller and purpose |
| GitHub webhook | No | **Inbound webhooks**, per endpoint. Select an internally encrypted HMAC-SHA256 signing secret. See [GitHub webhook setup and rotation](https://github.com/carverauto/serviceradar/blob/staging/docs/github-webhook-ingestion.md). |
| Vulnerability service | No | **Settings -> Security -> Vulnerability Service** |
| S3-Compatible Object Storage (`s3_compatible`) | No | **Settings -> System -> Camera Recording -> Recording & Storage** (`/settings/recording?tab=archive`), writer, optional reader, and optional retention slots; see [Camera archive storage](#camera-archive-storage) |
| gNMI | Yes | A configuration rule for NCM or a subscription rule or profile for telemetry. See [gNMI](#gnmi) |
| SNMP | Yes | The rule itself. A profile can bind the same credential; see [SNMP](#snmp) |

## Broker grant logs and history

Routine broker grant transitions (`issue`, `activate`, and `consume`) produce
debug logs only; they do not create new `ocsf_events` rows or appear as new
events in the observability UI. Enable debug logging when diagnosing these
transitions. Denial, revocation, and expiry continue to produce OCSF events.

Grant history remains recorded separately through AshPaperTrail in
`credential_broker_grant_versions`. This change does not remove previously
stored events. The `credential_resolution_audit_success_events` setting controls
secret-resolution events, not broker grant lifecycle logging.

A grant the broker refuses (scope mismatch, not active, expired, missing or
invalid expiry, or no resolvable secret) always writes a secret-resolution audit
row with outcome `denied`, the grant ID, the requested consumer, target and
location, and the denial reason. This happens even when routine success auditing
is off. If the audit row itself is rejected, the resolution is not failed:
core logs a redacted warning (identifying fields and rejected field names only,
never metadata or values) and emits the
`[:serviceradar, :credentials, :resolution_audit, :write_failed]` telemetry event.

## Secret-resolution audit rows

Every time the control plane resolves a stored credential it records who
resolved which secret, for what target, where, and with what outcome, in
`credential_secret_resolution_audits`.

A resolution made on its own writes one row. Testing a credential, resolving
the credential for one host, and an explicit SNMP target are all of this kind.

Compiling an SNMP or mapper configuration is different: it resolves the same
secret for every device a profile or credential rule selects. One compile
writes one row for each distinct secret, consumer and outcome, not one row per
device. The row's `metadata` says what it stands for:

| Key | Meaning |
| --- | --- |
| `resolution_count` | How many device resolutions the row stands for |
| `first_device_uid`, `last_device_uid` | The first and last device, in resolution order |
| `device_set_sha256` | SHA-256 over the device UIDs in resolution order, each followed by a newline |
| `run_id` | One value shared by every row the same compile wrote |
| `partition` | The partition the compile was for, when it has one |

The consumer columns name the profile, credential rule, device override or
discovery job whose credential was resolved, and `agent_id` names the agent
the configuration was compiled for. A row whose resolutions each targeted a device has
`target_kind` `device_set` and the digest as its `target_id`. A row with no
`resolution_count` stands for exactly one resolution.

To count resolutions rather than rows, sum `resolution_count` and count a row
without it as one. To check whether a device was in a compile, recompute the
digest from the devices the profile or rule selected at the time.

## Provider descriptors

The provider list, the auth methods, the credential fields, the purposes, and the
form's defaults come from provider descriptors. ServiceRadar combines approved,
signed plugin package manifests (`integrations.credential_profiles`) with
native descriptors owned by the platform.

Nothing is hardcoded in the web UI. If a provider is missing from the **New Rule**
dropdown, either its package is not imported and approved yet -- see
[Wasm Plugins](./wasm-plugins.md) -- or it declares `supports_rules: false` and is
credential-only. An empty **New Rule** menu reads "No approved integration
descriptors"; an empty **New Credential** menu reads "Import and approve an
integration package first".

## Create a credential

1. **New Credential** -> pick `<provider> - <auth method>`, for example
   `Proxmox VE - API token`. The choice fixes the provider and the auth method;
   there is no free-text provider field.
2. Fill in the fields the descriptor declared. They differ per method: an API
   token is one password box, a Proxmox token is user/realm/token ID/token secret,
   an SSH key is username/private key/passphrase.
3. Name it something you will recognise in a select box six months from now.
   `pve-iad-readonly` beats `proxmox`.
4. Save.

Public fields (a username, a Proxmox token user) are stored in the clear and shown
back to you. In the credential inventory, look under **Authentication** for the
public identity and under **Rotation** for the storage source. Secret fields are
encrypted and never re-rendered; to change one, save a new value over it.

Use **Search credentials and rules** to find either kind of record. The
credential link on a rule takes you to its inventory entry, where **Usage**
shows its consumers. **No consumers** shows only credentials with complete
usage data, no consumers, and no active grants. Deletion checks usage again.

## Create a rule

**New Rule** -> pick the provider. The form is prefilled from the descriptor's
`rule_defaults`, and only the controls it declares in `rule_controls`
are shown -- a provider that does not let you set allowed ports has no allowed
ports box.

Use **Create rule** on a compatible credential to preselect it, or pick
**+ Add new credential...** (or click **New credential**) on the rule form to
create and select one without losing the rest of the form. Changing to an
incompatible authentication method clears the selection.

A worked Proxmox example, which exercises most of the fields:

| Field | Value | Why |
| --- | --- | --- |
| Name | `pve-iad-inventory` | Site plus purpose. It appears in the Consumers panel and in audit records. |
| Provider | `proxmox` | |
| Priority | `100` | The default. Lower wins; see [Priority](#priority). |
| Secret | `pve-iad-readonly` | Only credentials matching this provider and auth method are offered. |
| Auth method | `proxmox_api_token` | |
| Purpose | `inventory_enrichment` | Not `console_access`; see [Purposes](#purposes). |
| Scope type / value | `agent` / `agent-iad-01` | The agent that can reach the PVE management network. |
| Target query | `in:devices metadata.proxmox_candidate:true` | The manifest default. |
| TLS policy | `verify` | Proxmox inventory enrichment refuses anything else. |
| Allowed ports | `8006` | |

Save. The rule is enabled by default and materialises within a reconciliation
cycle.

Nothing on this form makes `verify` succeed against a node whose certificate the
agent does not trust. That is agent-side configuration, and for Proxmox it also
depends on the node certificate's SAN list -- see
[CA trust material](#ca-trust-material) and
[Proxmox: TLS Verification and Node Certificates](./proxmox.md#tls-verification-and-node-certificates).

### Purposes

A purpose defines what the credential can be used for. Each provider's
descriptor declares the available purposes. Common examples follow.

| Provider | Purposes |
| --- | --- |
| `proxmox` | `inventory_enrichment`, `console_access` |
| `unifi-protect` | `camera_inventory`, `camera_stream` |
| `axis` | `camera_inventory`, `camera_stream` |
| `opentext-nom` | `device_inventory` |
| `netbox` | `inventory_sync` (from `<first-release>`; see [NetBox](#netbox)) |
| `awx` | `automation_execution` |
| `vulnerability-service` | `vulnerability_check` |
| `s3_compatible` | `camera_archive_write`, `camera_archive_read`, `camera_archive_retention` |
| `gnmi` | `gnmi_subscribe`, `gnmi_config` |
| `snmp` | `snmp_monitoring` |

For plugin rules that provision assignments, each purpose materialises its own
assignment with its own grant. Ticking `camera_inventory` and `camera_stream`
on one UniFi Protect rule produces two assignments, one per plugin.

Keep purposes separate when the access they imply is different. A read-only
Proxmox API token belongs on an `inventory_enrichment` rule; SSH shell access
belongs on a separate `console_access` rule with its own credential. Selecting
`console_access` reveals a **Console credential users** fieldset -- at least one
role, user/IdP subject, or IdP group must be named, and ServiceRadar rechecks
those selectors when the console stream attaches.

### Scope type and scope value

Scope answers "which edge path may hold this grant". It is the blast radius.

| Scope type | Scope value | Use when |
| --- | --- | --- |
| `agent` | an agent ID (searchable by ID, host name or IP address when agents are known) | The normal case. One agent reaches the appliance. |
| `gateway` | a gateway ID | Several agents behind one gateway may need it. |
| `partition` | a partition name | A whole partition legitimately shares the credential. |

Which scope types are offered comes from the provider descriptor. SNMP, for
example, declares `agent` only.

Scope is enforced independently of the target query. A device that matches the
query but is assigned to an agent outside the scope gets no grant -- the Preview
panel's **Matched** and **In Scope** counts are exactly this difference.

### Target query and the Runtime column

The target query is SRQL. It selects the devices the rule applies to, and the
selection is re-evaluated -- a device that starts matching tomorrow is covered
tomorrow.

The rule always covers every device the query matches, so the query may not
contain `limit:` or an aggregation such as `stats:`; see
[Target queries](./srql-language-reference.md#target-queries).

Look under **Runtime** in each rule row for its target selection badge and last
activity. The fields stack when the settings pane is narrow. The badge shows one
of five values:

| Badge | Meaning |
| --- | --- |
| `SRQL` | The rule's own target query selects the targets. This is the normal case. |
| `Auto` | The rule additionally has **Allow auto-discovery credential trials** ticked (`metadata.auto_discovery_enabled`). |
| `Scheduled` | A `producer_schedule` provider whose recurring refresh is enabled. |
| `On demand` | A `producer_schedule` provider whose schedule exists but is not enabled. Use **Run Now**. |
| `Pending` | A `producer_schedule` provider whose schedule has not been provisioned yet. Wait for credential reconciliation. |

OpenText NOM is the only `producer_schedule` provider shipped today, so the last
three badges only appear on an `opentext-nom` rule.

A `producer_schedule` profile may bind several schedules of one package from a
single rule (`provisioning.schedule_ids`, see
[Package-declared integrations](./wasm-plugins.md#one-credential-rule-several-schedules)).
The badge then reports the primary (first listed) schedule. All of a rule's
schedules share its recurring-refresh switch, so they are armed or disarmed
together. The rule form's **Cadence** applies to the primary only; the form
lists the other schedules with the package default cadence each one keeps.

`Auto` is Proxmox-specific today and worth understanding before ticking it. An
enabled Proxmox `inventory_enrichment` rule with auto-discovery on makes the
mapper compile `proxmox_candidate_probe_enabled` into its job options. The mapper
then runs an **unauthenticated** HTTPS fingerprint against port `8006` on
reachable hosts and stamps anything that answers like a PVE web UI with
`metadata.proxmox_candidate=true` (plus `proxmox_candidate_source`,
`_evidence`, `_observed_at`, `_port`, `_service`, `_title`). Because the Proxmox
manifest's default target query is
`in:devices metadata.proxmox_candidate:true`, those devices then become rule
targets and receive credentialed collection.

So `Auto` widens the target set from "devices you named" to "devices that
answered a probe". The fingerprint itself sends no credential, but the
credentialed collection that follows does. Leave it off unless the rule's scope
can only reach the intended PVE network and the token is read-only.

### Priority

For network configuration management (NCM), see
[device overrides and rule selection](https://github.com/carverauto/serviceradar/blob/staging/addons/ncm-chasm/README.md#device-overrides-and-rule-selection).

For rules ranked by priority alone, the **lowest numeric priority wins**.
Give a narrow site rule priority `50`
to override a broad fallback at `100`. Preview lists overlaps under
**Credential Conflicts** with the count of shared devices.

For plugin target policies, a tie for first place on an identical target
query stops reconciliation. When different queries overlap in a consolidated
assignment, the planner compares priorities per device. A tie for first place
excludes that device and records a conflict. Other devices can still run.

### TLS policy

`verify` (the default) or `skip_verify`.

:::caution Not in 1.4.49
**The TLS Policy control renders whenever the provider declares transport rule
controls and the selected auth method is not an SSH one.** Through 1.4.49 the
control was rendered only when the selected auth method also declared a
non-empty `tls_policies` list, while the save path required a valid `tls_policy`
unconditionally. UniFi Protect and Axis declare `rule_controls.transport: true`
but no per-method `tls_policies`, so on those two providers the input was never
drawn, the browser submitted nothing, and every save failed with
`Invalid TLS policy`. There is no way to save such a rule on 1.4.49 or earlier
-- see [Invalid TLS policy](#invalid-tls-policy-when-saving-a-rule).

The merged fix keys the control on `rule_controls.transport` plus the auth
method declaring no `ssh_host_key_policies`, so an SSH transport -- which has no
TLS policy to choose -- keeps the SSH Host Key Policy control instead. An auth
method that declares no `tls_policies` is offered the full set, and a
`tls_policy` that is absent on submit falls back to the resource default
(`verify`) rather than failing the save.

First release containing the fix: `<first-release>`.
:::

When the selected auth method narrows the permitted policies, only those are
offered. An auth method that declares no `tls_policies` narrows nothing, and
every policy stays on offer -- which is how core has always read an absent list.

Some methods narrow it to nothing else. Proxmox's `proxmox_api_token` declares
`tls_policies: [verify]`, so the select offers only `verify`, and
`inventory_enrichment` is additionally checked at resolution time -- a
`skip_verify` rule fails closed with `proxmox_tls_verification_required` and no
grant is ever minted.

`skip_verify` is appropriate for an appliance whose certificate you cannot
replace and whose network path you already trust -- a camera on an isolated VLAN
reached by an agent on that VLAN. It is not appropriate anywhere the credential
being sent is worth more than the appliance: Proxmox inventory enrichment writes
into device identity, so a machine-in-the-middle there is an identity-forgery
primitive, which is why the check refuses rather than warns.

Where you want verification and the appliance has a private or self-signed
certificate, do not reach for `skip_verify`. Give the agent the trust anchor
instead.

### CA trust material

**On 1.4.49, trust for plugin HTTP is configured on the agent, not on the rule.**
The agent builds one host-owned HTTP client for every Wasm plugin call. Its trust
roots are the operating system pool plus every PEM bundle listed in
`plugin_http_trusted_ca_files` in `agent.json` (Helm:
`agent.pluginHTTPTrustedCAFiles`, which already includes the ServiceRadar runtime
CA). Those roots **augment** the system pool -- they widen what the agent will
accept, they do not restrict it to your CA.

Three properties of that client decide every question below:

- Wasm modules never see the bundle contents and cannot select or replace the
  roots.
- If a configured path is unreadable, oversized, or holds no certificate, the
  agent disables outbound plugin HTTP entirely rather than falling back.
- Hostname verification is normal Go TLS verification against the URL the agent
  actually dials. When that URL has an IP literal for a host, the certificate
  must carry that address as an `IP Address` SAN; a `DNS` SAN never matches an IP
  literal.

Restart the agent after changing the bundle.

:::caution Not in 1.4.49
**`ca_bundle_pem` and `server_cert_fingerprint` on a credential rule.** A rule
carries two optional, mutually exclusive columns:

- `ca_bundle_pem` -- a PEM chain, rejected at save time if it does not parse as
  unencrypted `CERTIFICATE` blocks or if any certificate in it has expired.
- `server_cert_fingerprint` -- a leaf pin, `sha256:` followed by 64 lowercase hex
  characters.

Both are validated when the rule is saved rather than at first use, and supplying
both is rejected by an Ash validation and by a database check constraint. They
are stored in the clear: a CA certificate and a fingerprint are trust anchors,
not authenticators, so an operator can read back what a rule trusts and the
values never go through the credential broker.

The Credential Rules form renders both fields wherever a provider declares
transport controls. The Proxmox manifest passes the selected trust material as
`$source: rule` into the agent's host-authority binding. Unlike
`plugin_http_trusted_ca_files` above, a rule's trust material **replaces** the
system trust store for that rule's destinations rather than widening it: a rule
pinning a private CA is asking for that anchor, and keeping the public roots
would still accept any publicly-trusted certificate for the same origin. The
bundle or fingerprint never reaches the Wasm guest. A bundle retains normal
certificate-chain and hostname verification; a fingerprint instead accepts only
the exact leaf certificate whose SHA-256 digest matches the pin, without chain,
hostname, or expiry verification.

Proxmox is the case that forced this. Inventory enrichment mandates `verify`, the
controller origin is always an IP literal, and a binding carrying
`insecure_skip_verify` is rejected outright. Pinning the cluster CA allows normal
TLS verification against that private CA. See the Proxmox provider section for the
procedure.

First release containing these: `<first-release>`.
:::

### Allowed ports

A comma- or space-separated list of ports (1-65535) the grant may be used
against. The manifest supplies a default: `8006` for Proxmox, `443, 7447` for
UniFi Protect, `443, 554` for Axis, and (from `<first-release>`) `443, 8443` for
NetBox. Narrow it, do not widen it -- a rule that
allows `443` and nothing else cannot be redirected at an SSH daemon.

### SSH host key policy

Shown only for auth methods that declare host key policies (today, Proxmox's
`ssh_private_key`). `known_hosts` when the agent has a managed known-hosts file,
`trust_on_first_use` for first-connection pinning, `skip_verify` only for
temporary testing.

### Collect events

Shown only when a provider's manifest reads `collect_events` from rule metadata
in its provisioning consumers (today, `axis`). Defaults to the manifest's
`default` value, and saving updates `metadata.collect_events` while preserving
other metadata on the rule. See
[AXIS camera fleets](./wasm-plugins.md#axis-camera-fleets) for how the AXIS
plugin uses this setting.

### Event delivery

Shown only when a provider's manifest reads `event_mode` from rule metadata and
the approved plugin version supports live delivery (`axis` from plugin version
0.8.0). **Sampled** (`pull_websocket`, the default) reads a few events at every
poll. **Live** (`listen_websocket`) has the agent keep a connection to every
matched device open. Both need **Collect events**. A rule already set to
`mqtt_push` or `disabled` through its metadata keeps that value until you choose
another. See [Live AXIS events](./wasm-plugins.md#live-axis-events).

## How a rule reaches a plugin

1. **Materialisation.** A reconciliation worker resolves the rule's target query
   and scope for each eligible agent. By default the policy ID is
   `network-credential-rule:<rule id>[:<purpose>]`. With
   [rule consolidation](./wasm-plugins.md#consolidated-credential-rules),
   the **Consumers** panel can show the same assignment for several rules.
2. **The params template.** The assignment's `params` are rendered from the
   manifest's `provisioning.consumers[].params` template. It carries a
   `credential_broker` grant scope -- grant type, credential rule ID, secret
   reference, consumer, target, resolution location, TTL, the header to inject,
   and an allow-list of methods and paths -- plus a `<field>_secret_ref`
   placeholder such as `api_token_secret_ref`. No secret value is in the row,
   and no grant is minted here: the row records the scope a grant will be
   issued for, without a grant id or expiry.
   Manifest `grant.payload` maps may add consumer-specific fields such as
   `auth_method` or `cache`. They cannot redefine canonical grant fields such
   as the secret or rule reference, consumer, target, injection settings,
   allow-list, TTL, schema, grant ID, or expiry; ServiceRadar rejects those
   descriptors and enforces the same boundary when serializing a grant.
3. **Delivery.** For control-plane resolution, core resolves
   `<field>_secret_ref` to `<field>` in the delivered plugin config. AXIS
   uses the delivered password for camera authentication. Core refreshes
   grants and audits secret resolution independently for each rule. If one
   binding fails, other bindings still receive their credentials. References
   inside bindings count as usage when checking whether a credential can be
   deleted. Agents that resolve by binding receive the scope
   with no grant id or expiry, so grant rotation does not change their config
   version; core authorizes the binding against the current assignment and
   issues (or reuses a live grant of identical scope) when the agent resolves
   it at use. Other agents receive an embedded grant as before, except a live
   grant of identical scope is delivered again rather than minting a new one
   on every generation.
4. **Use.** The Wasm guest calls out through the host, which applies the grant's
   injection and allow-list and the manifest's egress permissions. For
   host-brokered paths the guest never sees the material.

Grants are short-lived (300 seconds for the providers above) and pinned to one
host, port, method set, and path set. There is no catch-all grant.

### Manual assignment credential bindings

A hand-entered network credential reference on a manual plugin assignment is a
separate path from the rule above. Binding a new credential reference there
requires the `settings.credentials.manage` permission; keeping or removing an
existing binding does not. Signed short-lived grant references and
policy-owned (`source: policy`) assignment create, update, and destroy are
system-only -- reconciliation performs them, operators do not. Unchanged
bindings survive ordinary edits and compatible package upgrades; a binding
that only becomes active under the new package schema needs reauthorization
with `settings.credentials.manage`.

## Row actions

Each rule row on the table offers:

| Action | What it does |
| --- | --- |
| **Preview** | Opens the target preview. Shown for every provider except `producer_schedule` ones, which get **Run Now** instead. |
| **Run Now** | Dispatches an immediate refresh. Shown for `producer_schedule` providers only, and disabled until the schedule is provisioned. For a provider whose profile binds several schedules (`provisioning.schedule_ids`), this dispatches the primary (first listed) schedule. |
| **Consumers** | Expands an inline panel listing the assignments this rule currently materialises: agent, plugin, purpose, enabled, last materialised. |
| **Edit** | Opens the rule form. |
| **Enable** / **Disable** | Flips `enabled`. A disabled rule matches nothing and mints no grants; existing grants expire on their own TTL. Disabling or deleting a rule, or narrowing its scope, disables the plugin assignments it materialised (for the agents it no longer covers) in the same save; each records why and who. |

**Preview** is the one to use before enabling anything. It shows:

- **Matched** -- devices the target query returns.
- **In Scope** -- of those, the ones whose agent falls inside the rule scope.
  This is the number that matters. Matched high and In Scope zero means the query
  is fine and the scope is wrong.
- **Agents** -- per-agent device distribution, so you can see which edge agent
  would receive the grant.
- **Conflicts** -- other rules of the same provider that also match these
  devices, with priority and overlap count.
- **Effective Inputs (dry run)** -- the rendered params template per purpose,
  including the plugin ID, the policy ID, the interval, and the timeout. Secret
  references are shown as references; secret material is never resolved or
  displayed here.

## Managing credentials from the API

Credential secrets, rules, and AWX/AAP controller registrations can be managed
through the authenticated admin API. See the instance's `/api/admin/openapi`
for resource paths and methods, and the
[CLI playbook guide](https://github.com/carverauto/serviceradar/blob/staging/js/cli/README.md#plugin-configuration-playbooks)
for repeatable apply usage.

Secret creation requires `name`, `provider`, `auth_method`, and a `values` map
whose keys match the provider's credential descriptor. Secret updates edit
`name` and `description`; rotation accepts a new `values` map for the existing
credential type. Responses omit secret payloads and ciphertext.

Rule create/update accepts TLS policy, `ca_bundle_pem`,
`server_cert_fingerprint`, allowed ports, and `metadata`. Put controller hosts
in `metadata.host` and plugin settings in `metadata.plugin_config`; the API
does not accept top-level convenience fields for these. A supplied `metadata`
map replaces the previous map, so merge existing keys before PATCHing it.
Explicit JSON `null` clears `ca_bundle_pem` or `server_cert_fingerprint`;
omitting them preserves their values.

AWX/AAP controller creation requires `name`, `base_url`, `agent_id`, and
`sync_credential_secret_id`. Optional execution and callback bindings use
`execution_credential_secret_id` and `callback_credential_secret_id`; PATCH
with JSON `null` clears either optional binding. The sync binding is required,
so `null` leaves it unchanged. Tokens are never echoed back.

Assignment responses include `plugin_id` for identity matching. Assignment
PATCH accepts `plugin_package_id` to select an approved package version.

CLI device-code tokens request `plugins.manage` for these calls
(`serviceradar-cli auth login --scope plugins.manage`). Existing authorization
policies are preserved on upgrade: an administrator must add `plugins.manage`
to the allowed scopes in **Settings -> CLI authentication**
(`/settings/cli-auth`) before login can request it. New policy rows include it
by default. Saving this page creates the singleton authorization settings row
if it is absent; otherwise, it updates only the CLI policy fields, preserving
the default role and IdP role mappings. The scope permits configuration calls
and plugin/package reads; each endpoint still checks RBAC:
`settings.credentials.manage` for secrets and
rules, `plugins.view` for plugin reads, and `plugins.assign` for assignment
writes. For controller access and the additional checks on credential use,
see [Ansible API permissions](./ansible-provisioning-api.md#authentication-and-permissions).

## Provider setup

### Proxmox VE

Proxmox inventory enrichment mandates `verify`, and ServiceRadar always dials a
PVE node at `https://<ip>:8006`, so the certificate work is not optional and it
is not satisfied by "signed by a CA we trust" alone. The full procedure, with the
commands and the reasoning, is
[Proxmox: TLS Verification and Node Certificates](./proxmox.md#tls-verification-and-node-certificates).
The short form:

1. **Create a least-privilege PVE token.** See
   [Proxmox: Least-Privilege Role](./proxmox.md#least-privilege-role). Record the
   user, realm, token ID, and token secret.
2. **Make the node certificate verifiable from the agent, for the IP the agent
   uses.** Two independent conditions, both required: the chain must reach a root
   the agent trusts (add the PVE cluster CA to `plugin_http_trusted_ca_files`),
   and the node certificate's SAN list must contain
   `IP Address:<that address>`. Inspect the SAN list before assuming;
   [proxmox.md](./proxmox.md#step-2-inspect-the-node-certificate-sans) gives the
   command and how to read its output.
3. **Create the credential.** **New Credential** ->
   `Proxmox VE - API token`. Stored public identity is `<user>@<realm>!<token_id>`;
   the token secret is encrypted.
4. **Create the rule.** Provider `proxmox`, auth method `proxmox_api_token`,
   purpose `inventory_enrichment`, TLS `verify`, allowed ports `8006`, scope the
   agent that reaches the PVE management network. Target query: start from
   `in:devices metadata.proxmox_candidate:true`, or name the hosts explicitly if
   you are not using auto-discovery.
5. **Preview, then enable.** Confirm In Scope is non-zero and the agent shown is
   the one you expect.

Console access is a separate rule with a separate credential -- see
[Proxmox: Console Access](./proxmox.md#console-access).

### UniFi Network

Create an API key on the UniFi Network controller and save it under
**New Credential** -> **UniFi Network - API key**. In the Mapper discovery
job, enter the controller URL and select the reusable credential in
**UniFi Network credential**. To use rules, leave the field unset. The UniFi
Network provider is separate from UniFi Protect.

For rule-based selection, create a UniFi Network rule for `mapper_discovery`,
scope it to the agent running the job, and set a target query that selects the
controller's inventory device. A direct binding takes precedence. Otherwise,
Mapper uses the first enabled matching rule in priority order and skips rules
whose target queries fail to evaluate. For an IP host, rules match the live
device that holds the IP in the Mapper's partition. For other hosts, a rule
can match any live device in that partition whose hostname or display name
matches the URL host, ignoring case. An existing inline key remains usable
when no rule matches. A controller identity read failure or failure to resolve
a matched rule's credential stops config compilation.

### UniFi Protect

The plugin talks to the **UniFi OS controller** (Dream Machine, Cloud Gateway, or
a UniFi OS console), not to each camera. Cameras are enumerated from Protect after
login. Full detail in [UniFi Protect](./unifi-protect.md).

1. **Create an API key in UniFi OS** under **Settings -> Control Plane ->
   Integrations**. Prefer this over a local admin account.
2. **Create the credential.** **New Credential** -> `UniFi Protect - API key`.
   (`UniFi Protect - Username and password` also exists if you cannot use a key.)
3. **Create the rule.** Provider `unifi-protect`, purposes `camera_inventory` and
   `camera_stream`, allowed ports `443, 7447`, target query
   `in:devices vendor:"Ubiquiti"`.
4. **Set the controller field.** The **UniFi OS / Protect controller** box
   (relabelled **UniFi Protect controller host** from `<first-release>`, when the
   control stops being UniFi-specific) takes the controller address -- hostname,
   IP, or a full URL, from which ServiceRadar keeps the host. The controller is
   almost always reached by a private IP such as `192.168.1.1`. Leave it blank
   only when the target query already resolves the controller device itself; the
   plugin calls that host, not a seed row's IP.
5. **TLS.** `verify` if the controller presents a certificate the agent can
   chain to and that is valid for the address the agent dials -- add the issuing
   CA to `plugin_http_trusted_ca_files` (see
   [CA trust material](#ca-trust-material)). `skip_verify` is defensible here when
   the controller still has its factory certificate and the agent is on the same
   trusted segment; unlike Proxmox, the UniFi grant is resolved at the control
   plane, so a `skip_verify` rule does relax the plugin's own transport.

Because the controller is on private address space, the plugin manifest must
declare `allowed_networks` covering it. A wildcard in `allowed_domains` does not
cover an IP literal by design. See the
[egress troubleshooting entry](#unifi-protect-reports-0-cameras-0-streams) for
which releases carry that declaration.

### Axis

Axis cameras are addressed directly over VAPIX; there is no controller.

1. **Create a dedicated camera account** on the cameras -- viewer or operator
   level, not root.
2. **Create the credential.** **New Credential** ->
   `Axis (VAPIX) - Username and password`.
3. **Create the rule.** Provider `axis`, auth method `username_password`,
   purposes `camera_inventory` and `camera_stream`, target query
   `in:devices vendor:"Axis"`. Scope the rule to the agent on the camera VLAN.
   For a proxy or NAT, replace the [default ports](#allowed-ports) with only
   the VAPIX and RTSP ports the agent connects to. Setting `http_port` or
   `rtsp_port` in metadata does not grant access to that port.
4. **TLS.** `verify` if the fleet has a managed CA you can add to
   `plugin_http_trusted_ca_files`. Axis cameras normally present a self-signed
   certificate issued per camera, which no shared anchor covers -- for a fleet,
   either install CA-signed certificates on the cameras or use `skip_verify` on
   an isolated segment.

Axis, like UniFi Protect, is reached by private IP and needs the manifest's
`allowed_networks` declaration -- see
[0 cameras, 0 streams](#unifi-protect-reports-0-cameras-0-streams) for which
releases carry it.

### OpenText NOM

OpenText Network Automation and NNMi authenticate with a **service-account
username and password**. They do not issue API keys. Full endpoint examples
(wrapper URL, NNMi origin, derived token URLs) are in
[OpenText NOM Inventory](./opentext-nom.md).

This provider is `producer_schedule`. The credential rule **is** the assignment:
the rule's **Scope Value** is the agent that runs the Wasm plugin. Do **not**
use **Admin -> Plugin Packages -> Assign to Agent**, and do **not** put the
password on package approval.

1. **Import and approve** `opentext-nom-inventory`. Until that is done, this
   page's **New Credential** / **New Rule** menus will not offer OpenText NOM.
2. **Create the credential.** **New Credential** ->
   `OpenText NOM - Username and password`. Store the NOM service account.
3. **Create the rule.** Provider `opentext-nom`, auth method
   `username_password`, purpose `device_inventory`, scope **agent** = the agent
   that can reach both Network Automation and NNMi.
4. **Fill plugin config on the same rule form**, not on Assign to Agent:
   `instance_id`, automation wrapper URL
   (`https://na.example.com/nom/api/automation/v1/wrapper`), and for
   NNMi-integrated installs the NNMi origin
   (`https://nnm.example.com:443`). Leave `token_url` blank; the plugin derives
   `{nnm_url}/idp/oauth2/token`.
5. Leave recurring refresh off. Use **Run Now** once **Consumers** shows the
   materialized assignment, then enable the daily cadence (`86400`).

The password stays in `network_credential_secrets`. The assignment row the rule
creates carries only a grant envelope. Runtime badges `Pending` / `On demand` /
`Scheduled` on this page apply to OpenText NOM; see
[Target query and the Runtime column](#target-query-and-the-runtime-column).

### AWX / AAP

AWX is **credential-only**: its descriptor sets `supports_rules: false`, so an AWX
token is a credential, bound to an Ansible Controller record. There is no AWX
credential rule, and the AWX bridge is a command bridge -- each dispatch carries
its own grant. Full detail in [Ansible Integration](./ansible.md).

Ansible settings changes are recorded under the signed-in user. In addition
to the relevant Ansible management permission, you need
`settings.credentials.manage` for the following actions.

- Create a controller, paste a token, or set or replace a sync, execution,
  callback, or legacy token reference.
- Change the controller's base URL, agent, or TLS verification while any token
  reference remains set.
- Set or replace a playbook repository credential or change its Git URL while
  a credential remains bound. The [provisioning API](./ansible-provisioning-api.md#configuration-lifecycle)
  has additional restrictions on repository credentials.

You can clear the execution or callback reference or rename a controller
without credential management permission. You can replace the required sync reference
but cannot clear it. The deprecated `credential_secret_id` stores a copy for
older pods. Setting either reference updates the other. If the sync field is
empty, the controller uses the deprecated copy for sync.

Resubmitting the ID already stored in `sync_credential_secret_id` repairs a
different deprecated copy without requiring credential management permission.
Explicitly filling an empty sync field or changing the deprecated field still
requires that permission, even if the credential is already in use for sync.

New or changed controller references require provider `awx` and kind
`api_token` or `opaque`. The controller skips this check for unchanged
references and for the credential already in use for sync when copied to
either sync field. Selecting that credential for execution or callback still
requires the AWX check.

1. **Create three purpose-scoped AWX tokens** in AWX, per
   [Ansible: store purpose-scoped tokens](./ansible.md#1-store-purpose-scoped-awx-api-tokens-in-the-credential-broker):
   a sync token, an execution token, and (for callback-enabled playbooks) a
   callback token.
2. **Create one credential per token.** **New Credential** ->
   `AWX / AAP - API token`. Name them for the purpose: `awx-prod-sync`,
   `awx-prod-exec`, `awx-prod-callback`.
3. **Bind them on the controller.** **Settings -> Ansible -> Controllers** ->
   add or edit a controller and select each credential in the Sync, Execution,
   and Callback fields.

Do not create an AWX credential rule. It will not appear in the **New Rule**
dropdown, and the AWX bridge does not read one.

### NetBox

NetBox has two independent paths, and they take their credentials differently:

- **Device inventory sync** (`netbox-inventory` Wasm plugin) reads its token
  from the plugin assignment's `sources[].api_token`, under **Admin ->
  Plugins** (`/settings/agents/plugins`). The plugin fails a source outright
  when that value is blank.
- **IPAM prefix tag import** (a core Oban worker) uses the NetBox source under
  **Settings -> Integrations**. It is not a credential-rule path and is not
  changed by the box below.

Setup for both is in [NetBox Integration](./netbox.md).

:::caution Not in 1.4.49
**The `netbox` credential profile.** Merged work adds an
`integrations.credential_profiles` block to
`go/cmd/wasm-plugins/netbox/plugin.yaml`, which makes NetBox a credential-rule
provider on this page. What the manifest declares:

| Field | Declared value |
| --- | --- |
| Provider / label | `netbox` / `NetBox`, `supports_rules: true` |
| Auth method | one: `api_token` ("API token"), credential kind `api_token`, a single required secret `api_token` password field, TLS policies `verify` and `skip_verify` |
| Purpose | `inventory_sync` |
| Scope types | `agent`, and nothing else |
| Rule controls | allowed ports, controller host, target query, transport |
| Rule defaults | scope type `agent`, allowed ports `443, 8443`, TLS policy `verify`; no target query |
| Provisioning | `target_policy`, consumer `netbox-inventory` declared `target_cardinality: single`, grant type `netbox_api_token` resolved at the control plane with a 300 second TTL |

Delivery follows the ordinary path in
[How a rule reaches a plugin](#how-a-rule-reaches-a-plugin): the stored
assignment row carries `api_token_secret_ref`, `credential_rule_id` and the
grant envelope rather than the token, and because the grant's resolution
location is the control plane, config delivery resolves that reference into
`api_token` in the config the agent hands the plugin. `base_url` is injected
from the rule's controller host -- the template reads rule metadata `base_url`,
then `host`, then `controller_host`, so an operator-set `base_url` wins and a
BASE_PATH deployment (`https://tools.example.com/netbox`) can be expressed.
`insecure_skip_verify` is derived from the rule's TLS policy being
`skip_verify`, and `page_size` / `timeout_ms` default to `100` / `30000`.

Four things to know before planning against it.

**The target set is only a delivery gate.** A NetBox instance is the rule's
controller host, not a resolved device: the sync walks the instance named by the
rule and ignores `inputs[].items[]`. The consumer is declared
`target_cardinality: single`, so the planner never chunks it: however many
devices the query matches, they arrive as one un-chunked assignment, and a
target set too large for one payload is an error telling you to narrow the
target query rather than a split into several assignments that would each
re-walk the whole instance. For that reason the manifest ships no default
target query: none would both resolve and stay small on every deployment, and
`limit:` cannot bound one (see [Target queries](./srql-language-reference.md#target-queries)). Set it to the
NetBox host's own device record (for example `in:devices ip:192.0.2.10`).

**The scope is `agent`, and the profile may not offer anything else.** Not
chunking the targets is only half of "one sync per instance". The other half is
that the materializer reconciles every agent a scope admits *separately*, so a
`gateway`- or `partition`-scoped rule would hand that same whole-instance job to
each agent underneath it: every one of them would walk the same
`/api/dcim/devices/` listing and emit another complete `snapshot_complete`
snapshot under the same `source_instance`. One assignment per `(rule, agent)`
pair is the intended emission; what has to be avoided is a rule that names
*many* agents, so the manifest declares `scope_types: [agent]` and
`IntegrationDescriptor` enforces it:
`validate_single_cardinality_scope_types/4` rejects any profile that pairs a
`target_cardinality: single` consumer with a wider scope list, and the rule form
draws its scope options from that same list. Core does not elect a runner
instead, because whether an agent can reach the NetBox host is an operator fact.
A rule that carries a wider scope anyway -- written before that validation, or
by something other than the rule form -- is skipped rather than delivered, and
the reconcile reports it as `single_target_rule_not_agent_scoped`.

**Give each NetBox rule a distinct target query.** Two `netbox` rules matching
the same devices in the same scope are a [priority](#priority) conflict and only
the winning rule materialises, so two instances behind one query means only one
of them syncs.

**A rule renders the plugin's flat single-source fields, not a `sources[]`
entry.** The plugin reads `sources[]` first and falls back to the flat fields
only when it is absent, so an assignment that still has a non-empty `sources[]`
ignores everything the rule delivers. Clear `sources[]` when you move a
single-source assignment onto a rule, and keep multi-source assignments on
hand-entered parameters.

An earlier revision of this profile defaulted to
`in:devices metadata.netbox_candidate:true`. Nothing in the tree writes that key
-- unlike `proxmox_candidate`, which the mapper stamps -- so every rule left on
that default matched zero devices and materialised nothing, silently. It has
been replaced by the default above; older notes describing it still say
`netbox_candidate`.

On 1.4.49 there is no `NetBox` entry under **New Credential** or **New Rule**,
no `netbox` provider, and no `inventory_sync` purpose -- the token is a plugin
assignment parameter and there is no rule to move it to.

First release containing the profile: `<first-release>`.
:::

### Vulnerability service

The key of the vulnerability service is credential-only: there is no rule.

1. **Create the credential.** **New Credential** -> `Vulnerability service - API token`.
2. **Select it.** **Settings -> Security -> Vulnerability Service**
   (`/settings/security/vulnerability-service`) -> switch on downloading and
   select the credential. This needs `settings.integrations.manage` and
   `settings.credentials.manage`.

A credential that the service uses cannot be deleted. See
[Endpoint Software Security](./endpoint-software-security.md#vulnerability-service).

### Camera archive storage

S3-Compatible Object Storage (`s3_compatible`) is a platform-owned,
credential-only native descriptor (`supports_rules: false`, `scope_types: []`,
`credential_kind: opaque`). Credential rules are not used because an immutable
`ArchiveBinding` destination (for example `https://objects.example.com`, region
`example-1`, bucket `example-archive`, and key prefix) together with the
`RecordingArchiveSettings` singleton defines the scope rather than a device SRQL
query.

1. **Create the credential.** **New Credential** ->
   `S3-Compatible Object Storage - Access key`. Enter the access key ID (up to
   256 bytes, stored as the public identity so operators can identify it in
   selectors without decrypting) and the secret access key (up to 512 bytes,
   encrypted at rest and never re-rendered). Create separate credentials if you
   isolate write, read, and retention IAM keys, or reuse the same stored
   credential when a single bucket key holds those permissions.
2. **Bind it on the recording archive settings.** **Settings -> System -> Camera
   Recording -> Recording & Storage** (`/settings/recording?tab=archive`) ->
   select the **Writer credential** (`writer_credential_secret_id`),
   optionally the **Reader credential** (`reader_credential_secret_id`), and
   optionally the **Retention delete credential**
   (`retention_credential_secret_id`). When the reader slot is left unset, read
   operations reuse the writer credential under a read-only `:reader` broker
   grant. When the retention slot is left unset, object retention is not
   enforced (`Object retention not enforced: no delete credential`) and
   ServiceRadar deletes nothing from the bucket.

No Helm value, Kubernetes Secret, mounted file, or environment variable supplies
camera archive bucket keys. At use time, `ArchiveCredentialResolver` resolves the
referenced secret into a short-lived broker grant locked to `https` on port
`443`, the active binding's host, and `/<bucket>/<prefix>/*` (`PUT`, `HEAD`, and
`GET` for `:writer` with purpose `camera_archive_write`; `HEAD` and `GET` for
`:reader` with purpose `camera_archive_read`; `DELETE` and `HEAD` for
`:retention` with purpose `camera_archive_retention`). See
[application-managed object retention](./camera-recording.md#application-managed-object-retention-and-object-tier-byte-budget)
for deletion behavior and supported bucket lifecycle rules. Rotating a
credential or switching `RecordingArchiveSettings` to another credential
record does not alter the immutable `ArchiveBinding` `destination_sha256`.

Three guardrails apply to bound archive credentials:

- **Split-duty authorization.** Editing archive settings requires
  `settings.recording.manage`, and selecting or changing the writer, reader, or
  retention credential additionally requires `settings.credentials.manage` (see
  [Roles & Permissions](./rbac-and-roles.md#camera-recording-and-storage-settings)).
  An administrator with `settings.recording.manage` alone sees only the bound
  credential's redacted name and a disabled selector explaining the missing
  permission.
- **Validation and disabled state.** `RecordingArchiveSettings` enforces
  restrictive foreign keys (`on_delete: :restrict`) and requires referenced
  secrets to be enabled, undeleted `s3_compatible` records of kind `opaque`. If a
  bound credential is later disabled, `/settings/recording?tab=archive` reports
  the credential issue and refuses to dispatch affected archive or retention
  operations.
- **Usage inventory and guarded deletion.** Bound credentials appear in the
  **Usage** section of each credential row on `/settings/networks/credentials` as
  `Camera archive (writer)`, `Camera archive (reader)`, and
  `Camera archive (retention)`, each linking to
  `/settings/recording?tab=archive`. `GuardCredentialDestroy` refuses deletion
  with `credential_in_use` while any of the three slots references the
  credential or a broker grant remains active; clear or replace the reference on
  `/settings/recording?tab=archive` and wait for active grants to expire first.

For end-to-end archive destination setup, retention rules, timeline playback,
and NVR settings tabs, see [Camera Recording & NVR](./camera-recording.md). For
NVR workload identity, local spool durability, and the deployment recovery
gate, see
[NVR runtime and replicated storage](https://github.com/carverauto/serviceradar/blob/staging/docs/nvr-runtime.md).

### Declarative checks, solution packs, and catalog repositories

Declarative checks, installed solution packs, and authenticated catalog
repositories all bind exclusively to CNPG credentials in
`platform.network_credential_secrets` or `platform.network_credential_rules`.
Exported check JSON, `.srpack` archives, and GitOps commits never contain
secret payloads or deployment-local secret/rule UUIDs -- they declare abstract
`credential_slots` instead (see
[Solution Packs & Declarative Checks](./solution-packs.md#typed-parameters-credential_slots-and-the-secret-free-guarantee)).

Three resources hold local foreign-key bindings to the unified credential store:

- **`DeclarativeCheckCredentialBinding`** (`platform.declarative_check_credential_bindings`):
  Maps a declarative check's abstract `credential_slot` to either a
  `NetworkCredentialRule` (preferred for dynamic `srql_devices` /
  `service_targets` fan-out) or a `NetworkCredentialSecret` (singleton checks).
  At execution time, `SecretBroker` issues short-lived `CredentialBrokerGrant`
  leases so `serviceradar-agent`'s `declarative-check-runner` WASI host injects
  credentials only on allowlisted origins.
- **`InstalledSolutionPackCredentialBinding`** (`platform.installed_solution_pack_credential_bindings`):
  Records the pack-level `credential_slot` bindings chosen during the Guided
  Install Wizard and projects them onto each installed check's
  `DeclarativeCheckCredentialBinding` rows so pack upgrades (`0.1.0 -> 0.2.0`)
  preserve local bindings without secret re-entry.
- **`CatalogRepository`** (`platform.catalog_repositories`):
  References an AshCloak-encrypted `:api_token` `NetworkCredentialSecret`
  (`credential_secret_id`) for private `:release_catalog` downloads and
  `:gitops_tree` HTTPS Git Data REST syncs over `ServiceRadar.HTTP.EgressClient`.
  The PAT is decrypted only inside `serviceradar_core` during sync and is never
  rendered in LiveView assigns or OCSF audit records.

**Usage inventory and guarded deletion:** All three resources enforce
PostgreSQL `on_delete: :restrict` foreign keys and are registered in
`ServiceRadar.Credentials.CredentialUsage`, `GuardCredentialDestroy`, and
`GuardCredentialRuleLifecycle`. Bound credentials and rules appear in the
**Usage** inventory on `/settings/networks/credentials`, and deleting a secret
or rule referenced by any `DeclarativeCheckCredentialBinding`,
`InstalledSolutionPackCredentialBinding`, or `CatalogRepository` is refused
with `credential_in_use` until the binding is cleared or replaced.

### Repository credentials

Repository managers also need `settings.credentials.manage` to attach or
replace a stored credential. While a credential is attached, the same permission
is required to change where the repository uses it.

- **Solution Pack catalog** -- repository URL, provider, mode, branch, base path,
  or push strategy. The catalog API returns HTTP 422 for a refused change.
- **Plugin repository** -- repository URL. New and replacement credentials must
  be API tokens with provider `github`. Keeping the current credential does
  not trigger a provider check.

The rule compares normalized values, so an equivalent URL spelling is allowed.
Repository managers without the extra permission can still edit other settings,
change the URL of a repository without a credential, or remove a credential
unless the repository uses `gitops_tree` mode, which requires one.

### gNMI

For [network configuration management](https://github.com/carverauto/serviceradar/blob/staging/addons/ncm-chasm/README.md#gnmi-setup-and-transport-selection),
create a `gnmi` rule with purpose `gnmi_config`. Scope it to the target and
allowed port. Choose `username_password` or `client_certificate`. For mTLS,
store both the client certificate and private key in PEM format. A reference
alone is insufficient. Add the CA bundle when required. A subscription-only
rule cannot authorize configuration access.

Streaming telemetry uses `gnmi_subscribe`, backed by encrypted storage in
`platform.network_credential_secrets` and audited through `CredentialUsage`,
`GuardCredentialDestroy`, and `CredentialBrokerGrant` (`consumer_kind: :gnmi`).

Unlike static config files, NATS KV desired-state documents
(`serviceradar-gnmi-desired`) **never contain device passwords or keys**.
Instead, Core attaches only scoped grant metadata (`grant_id`, `secret_ref`,
`purpose: "gnmi_subscribe"`, `expires_at`, and `redeem_subject`).

1. **Create the credential.** **New Credential** -> `gNMI - Username and password`
   (or optional client mTLS reference).
2. **Create a rule or bind it in a gNMI Profile.** Set purpose `gnmi_subscribe`,
   verified TLS policy (`verified_tls` with `require_alpn_h2: true`), allowed
   ports (`6030`, `9339`, `57400`, `50051`), and SRQL target query.
3. **Memory-only redemption & proactive renewal.** The `serviceradar-gnmi-collector`
   daemon redeems `grant_id` into RAM only via NATS request-reply
   (`serviceradar.control.gnmi.credentials.redeem`, authenticated by collector
   `component_id`, `grant_id`, `device_uid`, and `endpoint`) or Core mTLS HTTP
   (`POST /api/edge/gnmi/credentials/redeem`). When present in the encrypted
   credential, Core returns `ca_pem`, `client_cert_pem`, and `client_key_pem`
   in the redemption response. Core proactively renews grants
   at `<= 50%` remaining TTL and publishes updated KV revisions so healthy gNMI
   streams renew without dropping; expiry, revocation, or rotation tears down
   the session and zeroizes in-memory secrets.

See [gNMI Streaming Telemetry](./gnmi.md) for the full 3-step profile workflow.

### SNMP

SNMP is a protocol ServiceRadar speaks itself, so its descriptor is
platform-owned rather than package-published. It supports rules, scoped to
agents, with one purpose (`snmp_monitoring`) and two auth methods:

- `community` -- a community string, and an optional **SNMP version** (`v1`
  or `v2c`, default `v2c`). A credential stored without a version is used as
  v2c. The version travels with the credential, so a discovery job that
  references it sends v1 when the credential says v1.
- `v3` -- username, security level, and the authentication and privacy
  protocol and password that level uses.

The security level and both protocols are chosen from lists, not typed. A new
credential starts on `authPriv` with SHA-256 and AES (AES-128). The level decides
which fields the form shows and which are stored:

| Security level | Fields shown and required |
| --- | --- |
| `noAuthNoPriv` | username only |
| `authNoPriv` | authentication protocol and password |
| `authPriv` | authentication and privacy protocol and password |

A field the chosen level does not use is not stored, even if it was filled in
before the level was changed. MD5, SHA (SHA-1) and DES are marked legacy; they
remain available for devices that support nothing stronger. The same rules are
enforced when a credential is created or rotated through the API: a level or
protocol outside the list is refused with the field named.

Rotating a credential replaces it completely. The stored level and protocols are
not loaded into the rotation form, so choose them again along with the new
passwords. The one exception is the community SNMP version: left on
**Keep current version**, the rotation keeps the stored version; choosing `v1`
or `v2c` replaces it. Credentials saved before the lists existed keep working in whatever
spelling they were typed (`SHA-256`, `auth_priv`); a rotation rewrites them in
the listed spelling.

The rule form shows **Target Query**, defaulted to `in:devices`. A blank
target query is refused with `Target query is required`, and no rule is saved.

1. **Create the credential.** **New Credential** ->
   `SNMP - Community string (v1 / v2c)` or `SNMP - SNMPv3 user`.
2. **Bind it on a profile.** **Settings -> SNMP Profiles** (`/settings/snmp`) ->
   pick the credential instead of "Store on this profile (encrypted here)". A
   profile form can also tick "save as reusable" to promote the values typed there
   into a shared credential and bind to it.

Binding a different credential removes any community string or v3 password the
profile still stores inline; the resolver never reads them while a credential is
bound. Changing only the SNMP version removes nothing. To remove one stored value
yourself, tick **Remove stored ...** under **Stored on this profile** on the edit
form and save. A blank password field keeps the stored value.

Only credentials of kind `snmp` are offered on an SNMP profile; the resolver
cannot read any other payload shape. For polling, use internally stored
credentials. The SNMP compiler has no broker grant to resolve external
references, even when the provider is enabled.

**The one remaining file-based credential path.** The Go agent still reads SNMP
community strings and v3 passwords from a local file when one is present:

```text
/etc/serviceradar/snmp.json            # Linux
/usr/local/etc/serviceradar/snmp.json  # macOS
```

This predates the credential store and is the only supported non-database
credential source left. Migrate it by creating the equivalent SNMP credential
above, binding it to the profile that covers those targets, and then removing the
credentials from the file. Do not add new deployments to this path.

#### Manual SNMP target credentials

A manual (legacy) SNMP target uses the following credential order:

1. the matching inventory device's SNMP override;
2. a monitoring rule scoped to the polling agent or its partition whose target
   query selects that device;
3. the target's own credential;
4. the credential of the profile the target belongs to.

The compiler matches the host within the agent's partition, ignoring case.
It checks confirmed IP aliases, device UIDs, IP addresses, hostnames and
device names in that order. If the first matching field identifies multiple
devices, or no field matches, credential selection starts at step 3. Otherwise the same
device determines both credential selection and
[polling affinity](./snmp.md#polling-across-agents).

If the broker refuses the selected credential or the credential is
incomplete, the compiler skips the target without trying a later credential.
A target with no usable credential is not polled; the compiler logs a warning
and emits `[:serviceradar, :snmp, :target_without_credential]`, and the
profile's list of manual targets marks a target **No credential** when neither
it nor its profile has one.

A manual target that compiles with a credential and pollable OIDs replaces
a query-selected target for the same host. The compiler trims whitespace
and ignores case when comparing hosts. Only the manual target's OIDs apply.

Before this, an explicit target on a host that belongs to a device ignored the
device's override and its profile's credential: it was polled with a matching
rule, else its own credential, else not at all.

Before this, a target whose host had no device record was polled with the first
SNMP rule scoped to the agent or its partition, whatever its target query, even
when the target had a credential of its own. On upgrade, a one-off background
job binds each such target that has no credential of its own to the credential
that rule used, when every agent polling the profile used the same one. A
target with its own credential is now polled with that credential instead of
the rule's.

#### Mapper target credentials

Mapper uses the shared SNMP resolver for known inventory devices named by
manual seeds (IP, hostname, or device UID), devices selected by the job's
SRQL query, and known devices matching enabled SNMP rules in the compiling
agent's agent or partition scope. Query-driven runs resolve credentials for
the devices selected for that run. For a manual seed IP, Mapper looks up a
live device in its partition, preferring a current confirmed or updated alias
holder for the exact spelling. A lookup by equivalent IP spelling requires
one unambiguous holder. An identity read failure stops config compilation.
The resolver also covers known neighbors that discovery may encounter later.
Every other address, including seeds and
newly found neighbours without a device credential, uses the job's own **SNMP
Credential**, a reusable SNMP credential selected on the discovery job form. A
job can therefore keep a v2c credential while matching switches use scoped v3
credentials. The job credential never comes from the default SNMP profile, the
mapper host's credential, or a monitoring rule.

Changing where a stored credential is used needs the
`settings.credentials.manage` permission. This covers selecting a credential
for a job, controller, or device; a controller's URL or TLS verification while
it has a stored secret; and the seeds, SRQL query, and discovery mode of a job
that has an SNMP credential. Users without the permission can still edit the
other settings. See [repository credentials](#repository-credentials) for
Solution Pack and plugin repositories and [AWX / AAP](#awx--aap)
for Ansible controllers and playbook repositories.

An SNMP discovery job without a credential still saves and runs, but probes
only devices that have their own credential; the Discovery list marks it
**No SNMP credential**. A credential referenced by a discovery job cannot be
deleted while that reference exists.

On upgrade, a one-off background job gives each existing discovery job the
credential it was already using: the agent host's credential, the first SNMP
rule scoped to its agent or partition, or the default profile's credential.
Inline profile or device-override values are first saved as a reusable
credential. A job whose agents resolved different credentials, or none, is left
without one and shows **No SNMP credential**; select one on the job form. The
job never revisits a discovery job, so a later choice is not overwritten.

Resolved credentials are delivered by target IP. A credential-store read
failure fails mapper config generation, and the agent keeps its running
config. A broker refusal for one target, or two device records that resolve
to the same IP with conflicting credentials, suppresses SNMP for that
address before connecting or authenticating. That address is not retried
with the job credential. Other targets and API discovery stay in the
compiled config. The mapper compiler logs the read failure, the refusal,
or the conflict.

When no selected job performs SNMP discovery, Mapper skips per-target SNMP
credential resolution. Device, SNMP profile, credential rule, and credential
secret changes invalidate the compiled Mapper configuration so agents can
receive refreshed credentials.

## Troubleshooting

### UniFi Protect reports "0 cameras, 0 streams"

**Symptom.** A `CRITICAL` plugin result whose summary is a bare count, with
`details.collection_error` reading `host error -2 (http_request)`.

**Cause.** Egress denial, not a credential problem. `-2` is the host's
permission-denied code. The sandbox refuses to let an `allowed_domains: ["*"]`
wildcard expand to an IP literal -- a wildcard is a claim about DNS names, and
private address space is a much more sensitive reachability claim -- so a
literal-IP destination falls through to `allowed_networks`. If the manifest does
not declare the network the controller is on, the request is denied before a
socket is opened.

**Fix.** The plugin manifest must declare `allowed_networks` covering private
address space.

:::note Fixed in 1.4.48
**`allowed_networks` on the UniFi Protect, Axis, OpenText and AWX manifests.**
1.4.48 declares RFC1918 plus CGNAT `100.64.0.0/10` on all four (link-local
`169.254.0.0/16` is deliberately excluded: no controller is deliberately
addressed there). Through 1.4.47 those four manifests declared no
`allowed_networks` at all, so every literal-IP destination was denied and no rule
setting changed it.

The `netbox-inventory` manifest was never affected -- it has declared RFC1918
`allowed_networks` since 1.4.46, without CGNAT. `proxmox` is deliberately left
alone: its destinations are authorised by the host-authority binding, which
checks the manifest's allowed ports but not its host or network allow-lists.

On a release before 1.4.48 the only in-product workaround is to give the
controller a hostname that resolves for the agent, so the request matches
`allowed_domains: ["*"]` instead of falling through to `allowed_networks`.
:::

Publishing a manifest change is not enough on its own: assignments point at a
specific package version, so publish, register, and re-materialise the updated
package. Confirm with a **fresh** `service_status` row timestamped after the
rollout, not with a successful build.

### "Invalid TLS policy" when saving a rule

**Symptom.** Saving a UniFi Protect or Axis rule fails every time with
`Invalid TLS policy`, and there is no TLS policy control on the form.

**Cause.** The control was rendered only when the selected auth method declared a
non-empty `tls_policies` list, while validation required a valid `tls_policy`
unconditionally. Neither manifest declares the key, so the input was never
rendered, the browser submitted nothing, and the save could not succeed. Core
never agreed with the form here: an undeclared list already means "any policy
permitted" everywhere else.

:::caution Not in 1.4.49
The fix makes the control render whenever the provider declares transport rule
controls and the auth method declares no SSH host key policies, defaulting to the
full policy set when the auth method does not narrow it, and makes an absent
`tls_policy` on submit fall back to the resource default instead of failing the
save. It is merged but unreleased.

First release containing it: `<first-release>`.
:::

**On affected older versions.** The Credential Rules form cannot save a UniFi
Protect or Axis rule because it cannot submit the required policy. Releases
with the [credential admin API](#managing-credentials-from-the-api) allow the
rule to be created with an explicit TLS policy through that API. Earlier
releases without this API require an upgrade.

### "AWX configuration invalid: api_token is required (resolved from credential broker grant)"

**Symptom.** An AWX assignment fails on a 60-second cadence, forever, with that
message -- while `awx.ping` reports the controller reachable.

**Cause.** The AWX package is a command bridge: its token arrives per dispatch,
inside the grant that dispatch carries. Its assignment params hold no token by
design. An assignment without the `action-only:v1` capability also gets a periodic
runner, and that scheduled run invokes `run_check` with the assignment's own
params, which can never satisfy the check.

**Fix.** The failure is not a missing credential -- do not go looking for one.

:::note Fixed in 1.4.48
**`action-only:v1` on the AWX manifest.** 1.4.48 adds that capability to
`go/cmd/wasm-plugins/awx/plugin.yaml`, so the assignment is addressable through
`AgentCommandBus` without a periodic runner and the recurring failure stops.
Republish, register, and re-materialise the package after upgrading -- an
existing assignment points at the old package version and keeps its runner, so
the message survives the upgrade until the assignment is re-materialised.

Before 1.4.48 the message repeats on the assignment's cadence and is cosmetic:
dispatched AWX commands still carry their own grant and still work. Judge AWX
health from `awx.ping` and from an actual dispatch, not from this result.
:::

:::caution Not in 1.4.49
An action-only package that does not also declare `action-result-ingest:v1`
reports no plugin results, so the Services page does not track it as a plugin
service. The fix retires a card still showing the bridge's last failed result
from before re-materialisation the next time core reconciles plugin service
state, which it does every five minutes. A package that also declares
`action-result-ingest:v1` reports the results of its actions and keeps its card.
A streaming package keeps its card as well.

On 1.4.48 and 1.4.49, re-materialising the action-only package stops the
periodic failure, and the last failed card can stay on the Services page. Judge
AWX health from `awx.ping` and from an actual dispatch, not from that card.

First release containing it: `<first-release>`.
:::

### "NetBox inventory_sync has no sources configured"

**Symptom.** The `netbox-inventory` assignment reports `UNKNOWN` with that
message. On builds carrying the credential profile the wording is longer and the
condition behind it is narrower:

```text
NetBox inventory_sync has no source configured: set base_url and api_token, or attach a NetBox credential rule
```

**Cause.** The assignment named no source at all. The plugin reads `sources[]`
from the assignment params and falls back to the flat single-source fields only
when `sources` is absent. Through 1.4.49 that fallback engages only when
`base_url` is non-empty, so a half-configured flat source is reported as having
no sources; from `<first-release>` it engages as soon as any of `base_url`,
`api_token`, `source_id` or `source_name` is set, and a half-configured source is
then reported by the field it is missing instead.

**Fix.** Fill in `sources[]` on the plugin assignment under **Admin ->
Plugins**, with `source_id`, `base_url`, and `api_token` per source. See
[NetBox: Configuration](./netbox.md#configuration).

Related messages, all `UNKNOWN`, all naming the source that is short a field:

| Message | Meaning |
| --- | --- |
| `NetBox source <id> has no api_token configured` | The source entry exists, its token is blank. |
| `NetBox source <id> has an invalid base_url` | The base URL is blank or does not parse. From `<first-release>` a blank one is reported separately as `NetBox source <id> has no base_url configured`, and a malformed one appends the reason -- `NetBox source <id> has an invalid base_url: base url must be http or https`. |

Two more `UNKNOWN` results are about the configuration as a whole rather than one
source. `NetBox configuration could not be loaded` means the host returned no
configuration for the assignment. `NetBox configuration could not be parsed`,
from `<first-release>`, means it returned one the plugin cannot decode -- a flat
config with a mistyped field, or a `serviceradar.plugin_inputs.v1` envelope with
a malformed `template`.

On 1.4.49 there is no NetBox credential rule to configure any of this from, and
an API token in assignment params is the placement the credential model exists to
remove. Merged work adds the `netbox` credential profile -- see
[NetBox](#netbox) above for what it declares and what it does not fix.

### "proxmox_tls_verification_required"

**Symptom.** Proxmox inventory enrichment resolves no scope and mints no grant;
the error is `proxmox_tls_verification_required`.

**Cause.** The rule's TLS policy is `skip_verify`, and Proxmox
`inventory_enrichment` requires exactly `proxmox_api_token` with `verify`. The
check is fail-closed on purpose: Proxmox enrichment writes into device identity.

**Fix.** Set the rule's TLS policy to `verify`, then make `verify` succeed: add
the PVE cluster CA to the agent's `plugin_http_trusted_ca_files`, and confirm the
node certificate carries the agent's IP as an `IP Address` SAN. See
[Proxmox: TLS Verification and Node Certificates](./proxmox.md#tls-verification-and-node-certificates)
for the commands. Do not weaken the rule to `skip_verify`; that path is rejected
at resolution regardless of what the form accepted, and it would not relax the
plugin's transport anyway -- the agent refuses to inject a Proxmox grant into a
request that skips verification.

The same requirement applies to `console_access` when the auth method is
`proxmox_api_token`. SSH-backed console rules are checked against the SSH host key
policy instead, and fail with `proxmox_ssh_host_key_verification_required`.

### A rule saves but nothing happens

For rules that provision plugin assignments, work through Preview first:

| Preview says | Meaning |
| --- | --- |
| Matched 0 | The target query returns nothing. Test it on the Devices page. |
| Matched > 0, In Scope 0 | The scope is wrong -- the matched devices belong to a different agent, gateway, or partition. |
| In Scope > 0, no consumers | Materialisation has not run yet, or no approved package provides that purpose. The dry run flags `no approved package`. |
| Conflicts listed | Check [priority](#priority) for overlapping rules and ties. |

If Consumers lists assignments but the plugin still fails, the problem is past the
rule: check the plugin result's `details` and the agent log for the paired HTTP
host-call entries.

## Related pages

- [Proxmox VE Integration](./proxmox.md)
- [UniFi Protect](./unifi-protect.md)
- [NetBox Integration](./netbox.md)
- [Ansible Integration](./ansible.md)
- [SNMP Ingest Guide](./snmp.md)
- [gNMI Streaming Telemetry](./gnmi.md)
- [Wasm Plugins](./wasm-plugins.md)
- [Solution Packs & Declarative Checks](./solution-packs.md)
- [Camera Recording & NVR](./camera-recording.md)
- [RBAC and Roles](./rbac-and-roles.md)
- [TLS Security](./tls-security.md)
