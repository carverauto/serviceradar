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
embedded secrets.
To request a capture, grant `ncm.diagnostics.run` and select **Backup Now** on
the device's Configs page.

Command scripts require `ncm.scripts.execute`. When rollback on failure is
enabled, operators also need `ncm.configs.restore` to save the script or to
launch, pause, resume, or cancel its rollout. Approving a pending rollout
requires `ncm.configs.restore`.

## Script and diagnostic variables

For a template such as `show interfaces $iface`, enter a list in **Variables JSON**
when saving the template. Anchor the optional `regex` with `^` and `$` to match
the entire value.

```json
[{"name":"iface","type":"string","required":true,"regex":"^Ethernet[0-9]+/[0-9]+$"}]
```

At launch, supply an object such as `{"iface":"Ethernet1/2"}`. Core checks
defaults when saving and runtime values at launch. For a secret variable,
set `secret` to `true` and supply its value at launch without a plaintext default.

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
