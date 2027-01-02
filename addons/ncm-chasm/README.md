# NCM Chasm Native Add-on

Pure-Go `agent-sidecar` native add-on (`serviceradar-ncm-chasm`, `run_as: serviceradar`)
using Chasm for SSH and Telnet and OpenConfig gNMI for YANG devices with zero Python dependencies.

- Receives addressed commands (`<= 64 KiB`) via `record-return:v1` (`addons.returns.ncm.v1`).
- Runs interactive Chasm sessions for backups, diagnostics, parameterized CLI
  Command Scripts (`mode: "C_SEQUENCE"`), and Junos restores.
- Probes gNMI capabilities, reads YANG snapshots with Get and applies each
  target's deletes, replacements and updates in one atomic Set request.
- Relays verbatim configuration outputs and redacted execution traces in bounded chunks
  (`<= 256 KiB` per frame) via `record-relay:v1` (`addons.records.ncm.v1`).
- Keeps collector credentials off disk; redacts collector login credentials and `secret: true`
  runtime variables from Chasm histories and traces.

## Before the first backup

Approve the `ncm` add-on assignment for a Linux agent that reaches the device.
Core configures the add-on through the agent. Profiles default to `ssh`.
For CLI access, bind an NCM credential rule to the target in Credentials.
Telnet requires explicit `telnet` selection and a username and password.
Use it only on a trusted network because it sends credentials in cleartext.
For both CLI transports, use `ncm_backup` for backups and diagnostics only. Scripts
and restores require `ncm_config`, which also permits read-only operations.

The default `known_hosts` policy requires the device's SSH host key fingerprint
in OpenSSH SHA256 format. Set `expected_host_key` in the rule metadata or
provide a matching entry in the add-on's `known_hosts` map. The rule takes
precedence. A missing or mismatched fingerprint stops the connection.

Grant `ncm.configs.view` only to operators trusted with device secrets.
Native backups retain those secrets verbatim for rollback fidelity, so revision views
and diffs can expose them, while searchable indexes and search snippets scrub
embedded secrets such as ISAKMP keys and IKEv2 pre-shared keys.
On-demand captures require `ncm.diagnostics.run`. **Backup Now** on the
device's Configs page uses SSH. To choose another transport, send
`device_uid` and `transport` to `POST /api/v1/ncm/capture`. For gNMI, include
the same origin and paths used for the probe.

Command scripts require `ncm.scripts.execute`. When rollback on failure is
enabled, operators also need `ncm.configs.restore` to save the script or to
launch, pause, resume, or cancel its rollout. Approving a pending rollout
requires `ncm.configs.restore`.

## Switching from external imports to native backups

In `/ncm`, open **Profiles** to change an existing profile's **External NCM
Policy**. **Supersedes External NCM** (`supersede_external_ncm: true`) is the
default. Once that profile has captured a device and configuration kind,
Core acknowledges subsequent Wasm imports for that pair without recording
a capture or revision while the profile remains enabled and still covers
both. An on-demand backup alone does not trigger the switch.

To compare both sources, select **Shadow Coexist** on every matching profile.
In Config Backups, filter revisions by transport, masking status, or external
revision ID. Use capture history to see repeated imports of identical content.

## gNMI setup and transport selection

1. Bind a [gNMI configuration credential](../../docs/docs/credentials.md#gnmi)
   to the device and port. Use `gnmi_port` to override the vendor default
   and `gnmi_server_name` for the TLS server name.
2. On the device's **Configs** page, select **Probe Capabilities** with
   `ncm.diagnostics.run`. A DPI candidate or advertised model alone cannot
   establish read access. Check **Read Verified** after the CONFIG Get.
3. Set profile `transport` to `gnmi` for running configuration backups.
   Profiles default to `json_ietf`, origin `openconfig`, paths `["/"]` and
   `mtls`. Set `gnmi_paths` to restrict the backup to specific subtrees.
   Use `gnmi_tls_mode` of `tls` for password authentication without a client
   certificate. Startup configuration requires a CLI transport.

Use absolute paths such as `/interfaces`, with a single leading slash and
no trailing slash. Use `/` for the root. Omit `gnmi_origin` for `openconfig`
or set it to `""` for a device that expects an empty origin. Use the same
origin for the probe and the profile.

Explicit `gnmi` fails if the credential, verified scope, encoding or models
do not qualify. A password alone cannot satisfy an `mtls` request.
For mixed fleets, `auto` prefers eligible gNMI and falls back
to SSH when a matching SSH rule exists. Writes also require enablement on
the device or a matching profile (`gnmi_write_enabled`).

API clients can use `/api/v1/ncm/capabilities` with `device_uid`. GET reads
the cache (`ncm.read`), POST probes (`ncm.operate`) and PATCH sets the device's
`write_enabled` flag (`ncm.restore` and permission `ncm.configs.restore`).
Supply the intended `gnmi_origin` and `gnmi_paths` when probing a limited
scope. Never send raw credentials to the probe.

In Config Backups, expand the YANG tree to inspect a snapshot. Compare two
YANG JSON revisions with **Semantic Path Diff** (`mode=semantic` on
`GET /api/v1/ncm/diff`) to see added, removed and changed leaf paths.
In snapshot diffs and stanza paths, `/system/config` identifies the OpenConfig
origin and `:/system/config` identifies the empty origin. Other origins appear
as `origin:/system/config`. Use the unified diff to inspect the verbatim text.

## Implicit defaults in scheduled backups

Backup profiles default to `capture_implicit_defaults: false`. When enabled,
Chasm's built-in running-config backup uses `show_running_all` if the
[vendor catalog](../../go/cmd/serviceradar-ncm-chasm/vendors.json) defines it.
Otherwise it uses the usual running command. Startup captures and commands
in custom state machines are unchanged.

The revision flag `includes_implicit_defaults` records use of the expanded
command. A later capture with the same content hash can set this flag on
an existing revision. A subsequent ordinary capture does not clear it.

## Device overrides and rule selection

On the device's **Configs** page, **Effective Credential Rule** shows the
matching backup rule for SSH port 22 and the number of fallbacks. With
`ncm.diagnostics.run`, select **Test Access** to queue a running configuration
backup on port 22. To test an override on another port, pass `port` in the
JSON body of `POST /api/v1/ncm/devices/{device_uid}/test-access`. Check
**Rollouts** for the result. A successful backup verifies read access only.

With `settings.credentials.manage`, select **Add Device-Specific Override**
to create an encrypted credential and a rule for this device and the selected SSH port.
Choose the purpose and supply a username with either a password or an SSH
private key. For Cisco IOS, NX-OS, IOS XR and Arista EOS, add an optional
**Enable Password** if the device requires privilege elevation. Chasm uses
it when the initial prompt ends in `>`. Only credential managers see whether
an enable password is configured.

Core ranks eligible rules by scope first. Device rules and queries targeting
a single device with `in:devices uid:...` come first, followed by pool, agent,
gateway, partition and other rules. Within each group, lower numeric priority
wins. An explicitly bound rule is the only rule Core tries.

During a running execution, an SSH or enable authentication failure can
advance to the next matching rule, up to five rules total per phase. Core
records rule outcomes in the execution target's `credential_attempts` metadata.

## Script and diagnostic variables

Choose `cli_chasm` for CLI templates, `gnmi_set` for scripts or `gnmi_get`
for diagnostics. Use `dual` to provide both variants with shared variables.
For gNMI, keep the origin and element names literal. Place path variables
in list keys such as `/interfaces/interface[name=$iface]/config`. Supply a
JSON_IETF value template for update or replace and omit it for delete.
Diagnostics take paths and a data type (CONFIG, STATE, OPERATIONAL or ALL).

Preview a saved template without contacting the device by posting a
`variables` object to `/api/v1/ncm/scripts/:id/preview` or
`/api/v1/ncm/diagnostics/:id/preview` (`ncm.read`). The preview redacts
secret variables.

For a template such as `show interfaces $iface`, enter a list in **Variables JSON**
when saving the template. Anchor the optional `regex` with `^` and `$` to match
the entire value. The collector reserves `Username`, `Password`, `PrivateKey`
and `EnablePassword` regardless of case.

```json
[{"name":"iface","type":"string","required":true,"regex":"^Ethernet[0-9]+/[0-9]+$"}]
```

At launch, supply an object such as `{"iface":"Ethernet1/2"}`. Core checks
defaults when saving and runtime values at launch. For a secret variable,
set `secret` to `true` and supply its value at launch without a plaintext default.

When launching through the API, send `script_id` only for scripts,
`diagnostic_id` only for diagnostics and neither for backups. The generic
execution endpoint rejects `restore_revision_id`. Use `POST /api/v1/ncm/restore`
with `revision_id` and `device_uid` for a restore.

## Restore limits

Restores require `ncm.configs.restore`. If a masked capture creates or reuses
a revision, that revision stays marked as masked. **Restore** is disabled
and the restore API returns HTTP 422 with `cannot_restore_masked_revision`.
Choose a different, unmasked revision. `external_ncm` identifies an import
and cannot be used as a device transport.

A YANG restore uses gNMI Set for
the revision's captured scopes. Check the scope before restoring, since
`/` covers the root. If a Set outcome is ambiguous, Core reads back the
configuration instead of resending the mutation. Inspect the device before
retrying an indeterminate rollout.

For CLI restores, only Junos brace-format configurations
support full replacement with `load override terminal`. Junos `set` exports,
vendors requiring staged file replacement, and RouterOS cannot be restored
through this add-on.

The uncompressed CLI backup can be at most 4 MiB. The compressed, Base64-encoded
backup, sealed credentials, and command metadata must fit together in one
return message. With rollback on failure enabled, Core checks the complete
rollback command after the pre-change backup. If it exceeds the message
limit, Core stops the script for that device before applying any changes.
