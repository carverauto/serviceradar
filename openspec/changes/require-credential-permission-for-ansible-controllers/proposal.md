# Change: Require the credential permission where an Ansible controller uses a stored token

## Why
The controller admin API requirement names `ansible.controllers.manage` as the
only permission. A controller decides where stored AWX tokens are sent, so
choosing a token or changing its destination also requires
`settings.credentials.manage`, as it does for the other resources that use a
stored credential.

## What Changes
- Creating a controller, setting or replacing a token reference, and changing the
  address, agent, or TLS verification while a token stays bound also require
  `settings.credentials.manage`. A caller without it gets a validation error on
  the field.
- The API allows clearing execution and callback references with
  `ansible.controllers.manage`. It ignores a blank or null sync reference on
  update and rejects it on create. For direct resource updates, clearing sync
  requires `settings.credentials.manage` if it activates a different credential
  in the deprecated field.
- The sync reference and the deprecated reference hold the same credential after
  an update that sets either of them.
- A reference that is set or changed must point to an AWX credential. References
  already stored are not checked again, and neither is the credential already in
  use for sync when it is written to the sync or the deprecated reference.

## Impact
- Affected specs: `plugin-config-admin-api`
- Affected code: `ServiceRadar.Automation.Ansible.Controller` and its credential
  changes and validations, `/settings/ansible`, `/api/admin/ansible-controllers`
- Callers that hold only `ansible.controllers.manage` can no longer create
  controllers. They can still read, rename, enable, and disable them, and change
  their intervals.
- No stored row is rewritten.
