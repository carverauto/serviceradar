# OpenText Network Operations Management Inventory

This plugin imports a complete device inventory snapshot from OpenText Network
Operations Management (NOM) into ServiceRadar. Network Automation (formerly
HPNA) is the inventory collector; NNMi is an optional Layer-2 enrichment source
in the same stack.

The operator guide on the ServiceRadar docs site is
https://docs.serviceradar.cloud/docs/opentext-nom

## Do not assign this plugin from Plugin Packages

OpenText NOM is provisioned from [Credential Management](../../../../../docs/docs/credentials.md),
not from **Admin -> Plugin Packages ->
Assign to Agent**.

| Page | Use it for |
| --- | --- |
| Plugin Packages | Import and approve the signed package. Approval does not take a password. |
| Plugin Packages -> Assign to Agent | Do not use this for OpenText NOM. The agent is selected on the credential rule. |
| Credentials and Rules | Create the service-account credential, then a rule. The rule Scope Value is the agent that runs this Wasm plugin. Saving the rule creates the assignment and the daily schedule. |

NA and NNMi authenticate with a service-account username and password. They do
not issue API keys. Put that password in **New Credential -> OpenText NOM ·
Username and password**. Package approval and the assignment form never receive
it. The agent host performs the OAuth password grant; the Wasm guest never sees
the secret.

You need the `settings.credentials.manage` permission to manage that page. If
**New Credential** reads "Import and approve an integration package first",
approve `opentext-nom-inventory` and come back. Do not work around an empty
menu by filling Assign to Agent.

## Endpoints

Substitute your Network Automation and NNMi hosts. These are examples, not
customer URLs.

| Purpose | Example | Form field |
| --- | --- | --- |
| Network Automation UI (not used) | `https://na.example.com/` | Do not enter this. |
| Automation wrapper (inventory POST) | `https://na.example.com/nom/api/automation/v1/wrapper` | Automation wrapper URL (`api_url`), required |
| NNMi console origin | `https://nnm.example.com:443` | NNMi origin URL (`nnm_url`). Origin only: no path. |
| NNMi OAuth token (derived) | `https://nnm.example.com:443/idp/oauth2/token` | Leave OAuth token URL (`token_url`) blank. |
| Standalone NA OAuth token (derived) | `https://na.example.com/nom-na/idp/oauth2/token` | Used when `nnm_url` is omitted. Leave `token_url` blank. |
| NNMi attached-switch-port (optional) | `https://nnm.example.com:443/nnmi/api/disco/v1/attachedSwitchPort` | Not a form field. Called only when `nnm_url` is set and `l2_endpoints` is non-empty. |

### Automation wrapper URL

This is the Network Automation REST **automation wrapper**, not the NA web UI
and not an NNMi URL. In a default NOM install the path is
`/nom/api/automation/v1/wrapper` on the NA host.

The plugin POSTs JSON. Inventory uses `list device`. The plugin controls
the command and pagination (`startid`, `limitcount`). For the commands used
by NCM, see [Stored config retrieval](#stored-config-retrieval).

```json
{
  "command": "list device",
  "parameters": {
    "type": "Switch",
    "limitcount": 1000
  }
}
```

How to confirm the URL:

```bash
curl -k -X POST 'https://na.example.com/nom/api/automation/v1/wrapper' \
  -H 'Authorization: Bearer <token>' \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json' \
  -d '{"command":"list device","parameters":{"type":"Switch","limitcount":1}}'
```

A JSON device list means the URL is right. HTML, a login page, SOAP, or 404
means you have the UI origin or the wrong path.

Rules for `api_url`:

- Must be `https`.
- Must include the wrapper path (not `/` and not a trailing slash).
- Must not contain credentials, query parameters, or a fragment.
- If NA is behind a reverse proxy, keep that prefix and still end with
  `/nom/api/automation/v1/wrapper`.

Wrong values: `https://na.example.com/`, `https://na.example.com/nom-na/`,
`https://nnm.example.com/`, `https://na.example.com/nom/api/automation/v1/wrapper/`.

### NNMi origin and token URL

Two supported authentication layouts:

**NNMi-integrated** (typical production). Set `nnm_url` to the NNMi HTTPS
origin, for example `https://nnm.example.com:443`. The plugin requests the
token from `{nnm_url}/idp/oauth2/token`, then calls `api_url`.

**Standalone Network Automation**. Omit `nnm_url`. The plugin requests the
token from `{api_url origin}/nom-na/idp/oauth2/token` and includes OpenText's
documented NA OAuth `client_id` / `client_secret` form fields (`id1` /
`secret1`). Those are not ServiceRadar credentials. The service-account
username and password still go in the credential secret.

Leave `token_url` blank unless you must override the derived endpoint. When
both `nnm_url` and `token_url` are set, they must describe the same NNMi token
endpoint.

Confirm an NNMi token endpoint:

```bash
curl -k -X POST 'https://nnm.example.com:443/idp/oauth2/token' \
  -H 'Content-Type: application/x-www-form-urlencoded' \
  -H 'Accept: application/json' \
  -d 'grant_type=password&username=nom-svc&password=<password>'
```

A JSON body with `access_token` means password-grant against NNMi is the right
layout. Do not paste that token into ServiceRadar.

`nnm_url` is an origin: `https://nnm.example.com:443`, not
`https://nnm.example.com/nnmi` and not the token path.

## Create the credential and rule

1. Import and approve this package.
2. **New Credential -> OpenText NOM · Username and password**. Store the NOM
   service account. Name it for the environment (`nom-prod-svc`).
3. **New Rule -> OpenText NOM**:
   - Secret: that credential
   - Auth method: `username_password`
   - Purpose: `device_inventory`
   - Scope Value: the agent that can reach the wrapper host and NNMi. **This
     is the agent that executes the plugin.**
   - `instance_id`: stable identifier such as `nom-prod` (do not rename later)
   - `api_url`: wrapper URL from the table above
   - `nnm_url`: NNMi origin, or blank for standalone NA
   - `token_url`: blank
   - `l2_endpoints`: empty on the first import
   - cadence: `86400` (minimum `3600`)
   - leave recurring refresh off until **Run Now** succeeds

One rule is one agent. Two agents need two rules. After save, **Consumers**
must show a policy-owned `opentext-nom-inventory` assignment on that agent
before **Run Now** will dispatch.

## TLS

`insecure_skip_verify` is off by default. Turn it on only when Network
Automation and NNMi present untrusted certificates on a path the assigned
agent already trusts. The host then skips TLS verification for the OAuth token
request and the inventory / L2 HTTPS calls. Prefer installing a real CA on the
agent (`plugin_http_trusted_ca_files`) instead.

## Queries, schedule, and metadata

The default query collects devices with `type=Switch`. Operators can replace
it with up to eight named query sets using the allowlisted `list device`
filters in `config.schema.json`. The plugin always controls the command,
pagination cursor, and page size.

ServiceRadar provisions a daily inventory producer schedule (`86400` seconds,
15-minute timeout). Operators change cadence on the credential rule, within the
package bounds, or trigger **Run Now** from that rule.

## Stored config retrieval

The retrieve and sync actions read configurations already stored in Network
Automation. Neither opens a device session. Both use the inventory service
account, `instance_id` and `api_url`.

- Set `config_kinds` to `["running"]` (the default), `["startup"]` or
  `["running", "startup"]`. The plugin uses `list config` to select the newest
  available revision of each requested kind by `createDate`. The NCM entry
  records the NA `deviceDataID` as `external_revision_id` and a parseable
  `createDate` as `retrieved_at` in RFC 3339 UTC.
- Leave `mask_secrets` enabled for compliance checks. By default the plugin
  sends `"mask": ""` with `show config` so NA masks passwords and SNMP
  communities. Core blocks restore of revisions marked `secrets_masked: true`.
  Set `mask_secrets` to `false` only for backups that require secrets. This
  omits the mask flag and marks the entry unmasked. Treat even masked
  configurations as sensitive.

### Retrieve specific devices

Use `opentext-nom.config.retrieve` on demand or on a schedule (daily by
default, hourly minimum, five-minute timeout). The schedule stays disabled
until devices are configured. Supply up to 32 entries in `devices`, each with
a positive NA `device_id` and the corresponding ServiceRadar `device_uid`.
Both IDs must be unique within the batch. For a single device you can still
supply the two fields directly. Either form accepts optional `driver_name`,
`vendor`, `model` and `os` alongside the IDs to identify the NCM `vendor_syntax`.

Invocation `input_values` override configured values. A single-device request
overrides a configured batch and can fall back to the target's `device_uid`.
Missing or invalid IDs produce `opentext_nom_devices_invalid`. Duplicate IDs
produce `opentext_nom_devices_duplicate`.

Retrieval collects up to 64 MiB across the batch before staging any artifacts.
If retrieval fails, nothing is staged. Split larger batches into smaller runs.

### Sync an SRQL selection

For `opentext-nom.config.sync`, set `target_query` to an SRQL device query
scoped to the configured NA instance. The schedule delivers up to 1,000
devices through the agent's [paginated target feed](../../../../../docs/docs/wasm-plugins.md#paginated-target-feeds-get_target_page).
Omit `target_fields` to use the schedule defaults. An explicit list replaces
those defaults, so retain both of these fields.

- `metadata.integration_id` must match `opentext-nom:v1:<instance>:device:<id>`
  for the configured instance. A numeric NA device ID alone fails the target.
- `metadata.external_revision_ids` comes from the latest NCM capture for each
  device and kind. Core replaces stale device metadata. If the latest capture
  has no external revision ID, Core omits that kind even if an older capture
  had one.

Sync fetches a configuration when the watermark is missing or the NA revision
ID has changed. For a matching revision, the default `mask_secrets: true`
accepts either a masked or an unmasked capture and skips `show config` and
staging for that kind. With `mask_secrets: false`, sync fetches the same
revision again if the latest capture was masked. Sync stages each fetched
configuration as it goes.

Use `max_targets` (default 200, range 1 to 1,000) and `run_budget_seconds`
(default 1,440, range 60 to 3,600) to bound each run. The plugin reserves
10 seconds for result submission. Check batch coverage for synced, unchanged,
failed and skipped devices, and for targets truncated before delivery.
If the budget expires partway through a device, sync keeps committed entries
and counts the device as skipped unless a kind already failed.

### NCM results

Each configuration can contain up to 16 MiB of UTF-8 text. The plugin stages
it in chunks of at most 1 MiB. Viewer-readable result details contain
`serviceradar.ncm_config_batch.v1` metadata and artifact references only.
See [Config artifact lifecycle](#config-artifact-lifecycle) for cleanup.

An NA 401 or 403 aborts retrieval or sync. The result includes an incomplete
batch with coverage even if no artifacts were committed.

If a successful retrieval produces no capture, check the **External NCM Policy**
on matching profiles under **NCM -> Profiles**.

Network Automation must have the HTTP-JSON wrapper enabled
(`<option name="api/restwrapper/enabled">true</option>` in
`adjustable_options.rcx`, then restart NA services). Otherwise every request
returns HTTP 503 `Rest Wrapper is disabled`. Commands and token exchanges can
take 15-60 seconds, which is why `request_timeout_seconds` defaults to 120.

### OAuth token cache

NA's token endpoint is slow, so the agent host and the native local host reuse
the bearer token instead of logging in for every request. The cache is keyed by
the token URL, the full grant form (credentials included) and the TLS mode, so
rotated credentials never reuse a token. A token is reused for `expires_in`
capped at 15 minutes (NA advertises 3600 seconds but documents 20-minute
tokens), minus 60 seconds; a response without `expires_in` is not cached. A
`401` from NA evicts the token, and the rejected request is not replayed.
The agent broker's contract is in
`docs/docs/notification-plugin-authoring.md`.

The signed package declares the `opentext-nom` inventory source and these
provider-owned observation fields:

- `instance_id`
- `partition`
- `management_status`
- `exclude_from_poll`
- `collection_id`
- `last_observed_at`
- `software_version`
- `firmware_version`
- `driver_name`
- `geographical_location`
- `chassis_serials`

Canonical device fields are emitted on the discovery record: hostname, IP,
first chassis serial, vendor, model, type, managed status, availability, site
name, OS name/version, hardware info (memory, processor, port counts, stacked
chassis serials), and owner/contact. DIRE uses the first chassis serial as the
identity serial; stacked serials stay in `hw_info`.

On the credential rule, **When sources disagree, this source wins** sets
operator authority for `switch_port_attachment` and `vlan_uid` for this
instance.

## Interface config checks

The interface config check answers, for each endpoint: does the switch
interface it is plugged into carry the configuration we require? A common use
is network access control: an endpoint is compliant only if its access port has
the expected 802.1X stanza.

It reads the configuration NA has already stored. For each endpoint it takes
the switch and port from the endpoint's device record, asks NA for that one
interface block with `show configlet -host <switch> -start <start> -end <end>`,
and evaluates your checks against it. It never opens a session to a switch.

### Set it up

Create a credential rule with the **OpenText NOM interface config check**
provider in Credential Management, using the same NA service
account and `api_url` as inventory. The rule's cadence is how often endpoints
are checked (default hourly). Then set these advanced fields:

- `target_query`: SRQL selecting the endpoints to check, for example
  `in:devices switch_port_attachment.switch_hostname:%`.
- `target_fields`: device fields sent with each endpoint, one per line. It must
  include the field your check definition reads. Default:
  `switch_port_attachment`.
- `config_check`: the check definition, as JSON.

```json
{
  "attachment_field": "switch_port_attachment",
  "block_start": "interface {interface}",
  "block_end": "!",
  "checks": [
    {
      "name": "nac",
      "match": "all",
      "patterns": ["authentication port-control auto", "dot1x pae authenticator"]
    }
  ]
}
```

| Key | Meaning |
| --- | --- |
| `attachment_field` | Device field holding the switch and port: `switch_port_attachment` (default) or `metadata.<key>` such as `metadata.armis_access_switch`. A map with `switch_hostname`/`port`, or a `switch:port` string. |
| `block_start` | Start of the interface block; `{interface}` is replaced by the interface name. Default `interface {interface}`. |
| `block_end` | End of the block. Cisco IOS uses `!` (default); ArubaOS-Switch uses `exit`. |
| `interface_expansions` | Extra or overriding shorthand prefixes, for example `{"mgmt": "Management"}`. |
| `max_targets` | Endpoints checked per run (default 200, maximum 1000). Endpoints past the limit are recorded as `unknown` / `target_limit_exceeded`. The schedule delivers at most 200 endpoints per run. |
| `run_budget_seconds` | Time allowed for NA requests in one run (default 1440, range 60 to 3600; keep it under the 1800 second schedule timeout). Once spent, remaining endpoints are recorded as `unknown` / `target_limit_exceeded`. |
| `checks` | One or more checks. `name`: lowercase letters, digits and `_`, at most 44 characters. `patterns`: required text. `match`: `all` (default) or `any`. `regex`: treat patterns as regular expressions. `case_sensitive`: default false. |

Shorthand ports are expanded before asking NA: `gi` GigabitEthernet, `te`
TenGigabitEthernet, `fa` FastEthernet, `tw` TwoGigabitEthernet, `fi`
FiveGigabitEthernet, `twe` TwentyFiveGigE, `fo` FortyGigabitEthernet, `hu`
HundredGigE, `eth` Ethernet, `po` Port-channel. A port with no letter prefix
(ArubaOS-Switch `1/1/20` or `1`) is used as-is.

The switch name must be the host name NA knows the switch by. If a source
reports a different form (short name versus FQDN), point `attachment_field` at
a source whose names match NA.

### Results

Each check is recorded on the endpoint's device metadata:

- `config_check_<name>`: `compliant`, `non_compliant` or `unknown`.
- `config_check_<name>_detail`: `checked_at`, `switch`, `interface`, `reason`,
  and `missing` (the required patterns that were not found).

| Status | Reason | Meaning |
| --- | --- | --- |
| `compliant` | | The block satisfies the check. |
| `non_compliant` | | Required patterns are missing; see `missing`. |
| `non_compliant` | `interface_not_configured` | NA has no stanza for the interface. |
| `unknown` | `attachment_missing` | The endpoint has no usable switch/port. |
| `unknown` | `configlet_not_found` | NA does not know the switch. |
| `unknown` | `configlet_request_failed` | NA timed out or failed. |
| `unknown` | `target_limit_exceeded` | The endpoint was beyond `max_targets` or the run budget was spent, so it was not checked. |

The run summary and result details report coverage: how many endpoints were
skipped (`target_limit_exceeded`) and how many the query matched beyond the
200 the schedule delivers (`not_delivered`).

Find non-compliant endpoints with
`in:devices metadata.config_check_nac:non_compliant`. The configuration text
itself is never stored in results.

## Pre-production validation

Before enabling the daily schedule:

1. Run the focused Go tests and build
   `//build/wasm_plugins:opentext_nom_inventory_bundle` at the release commit.
   Publish it through ServiceRadar's protected first-party Wasm workflow.
2. Import and approve the signed package. Create a disabled credential rule
   for one test agent and confirm the generated form matches this package's
   schema and default `type=Switch` query. Confirm Assign to Agent is not how
   the package is enabled.
3. Use **Run Now** and compare the result with an OpenText Network Automation
   export produced with the same filters. Check total rows, device IDs,
   hostnames, addresses, vendor/model values, partitions, management status,
   and polling-exclusion state.
4. Read the `opentext-nom` source inventory through ServiceRadar and sample
   DIRE matches against devices discovered by another source. Source object
   and integration IDs must remain stable across a repeat collection, and the
   second delivery of the same collection must be idempotent.
5. Test invalid credentials, a provider timeout, and an oversized or malformed
   response. Each run must fail without activating a partial snapshot or
   replacing the previous complete inventory.
6. Inspect agent logs, command results, plugin results, source metadata, and
   audit events for usernames, passwords, authorization headers, and bearer
   tokens. None may be present.
7. Enable a shortened approved cadence for two successful collections, verify
   the same behavior through **Run Now**, then restore the daily cadence.

Rollback consists of disabling the schedule or revoking the package. Existing
source observations remain available for audit and canonical devices are not
deleted.

## Config artifact lifecycle

If staging fails, the plugin reports `opentext_nom_config_artifact_failed` in a
critical, incomplete result containing the references already committed, so Core
can delete them without ingesting a partial run. Core verifies the SHA-256
digest during ingestion and deletes staged NOM objects after both successful
and failed ingestion, including download or hash failures.
Each upload has a unique per-attempt key, so delayed cleanup cannot delete a newer run.
Core binds reads and deletes to the host-attested agent and assignment.
Cleanup failure remains retryable through retained plugin-result admission.

Delivery loss after a remote commit but before its reference is returned remains
an uploader lifecycle limitation: the plugin cannot delete an object whose
commit receipt it never received.
