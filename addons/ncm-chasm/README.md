# NCM Chasm Native Add-on

Pure-Go `agent-sidecar` native add-on (`serviceradar-ncm-chasm`, `run_as: serviceradar`)
embedding `github.com/google/chasm/go` with zero Python dependencies.

- Receives addressed commands (`<= 64 KiB`) via `record-return:v1` (`addons.returns.ncm.v1`).
- Executes interactive SSH Chasm FSMs for backups, diagnostics, parameterized CLI
  Command Scripts (`mode: "C_SEQUENCE"`), and Junos restores.
- Relays verbatim configuration outputs and redacted execution traces in bounded chunks
  (`<= 256 KiB` per frame) via `record-relay:v1` (`addons.records.ncm.v1`).
- Keeps collector credentials off disk; redacts collector login credentials and `secret: true`
  runtime variables from Chasm histories and traces.

## Before the first backup

Approve the `ncm` add-on assignment for the Linux agent that reaches the device
over SSH. In Credentials, bind an SSH credential to the target using an NCM
credential rule. Core configures the add-on through the agent.
Use `ncm_backup` for backups and diagnostics only. Scripts
and restores require `ncm_config`, which also permits read-only operations.

The default `known_hosts` policy requires the device's SSH host key fingerprint
in OpenSSH SHA256 format. Set `expected_host_key` in the rule metadata or
provide a matching entry in the add-on's `known_hosts` map. The rule takes
precedence. A missing or mismatched fingerprint stops the connection.

Grant `ncm.configs.view` only to operators trusted with device secrets.
Backups retain those secrets verbatim for rollback fidelity, so revision views
and diffs can expose them, while searchable indexes and search snippets scrub
embedded secrets such as ISAKMP keys and IKEv2 pre-shared keys.
To request a capture, grant `ncm.diagnostics.run` and select **Backup Now** on
the device's Configs page.

Command scripts require `ncm.scripts.execute`. When rollback on failure is
enabled, operators also need `ncm.configs.restore` to save the script or to
launch, pause, resume, or cancel its rollout. Approving a pending rollout
requires `ncm.configs.restore`.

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

Restores require `ncm.configs.restore`. Only Junos brace-format configurations
support full replacement with `load override terminal`. Junos `set` exports,
vendors requiring staged file replacement, and RouterOS cannot be restored
through this add-on.

The uncompressed backup can be at most 4 MiB. The compressed, Base64-encoded
backup, sealed credentials, and command metadata must fit together in one
return message. With rollback on failure enabled, Core checks the complete
rollback command after the pre-change backup. If it exceeds the message
limit, Core stops the script for that device before applying any changes.
