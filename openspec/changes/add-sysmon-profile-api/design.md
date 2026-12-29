## Decisions

Use the authenticated admin pipeline and require `settings.sysmon_profiles.manage`
in addition to the caller's existing Ash policies. Keep one implementation
of validation and change notification. Allow only the six method and path
pairs for the new grant. Do not grant general SRQL or other settings access.

Return JSON under `data`. PATCH changes only supplied fields. Reject unknown
fields and invalid values. POST to the collection's `preview` route accepts
a device target query and returns its match count without saving. A match
count describes targeting, not winning priority or successful telemetry.
An empty preview must never mean all devices. Explicit `in:devices` remains
available for an intentional fleet profile. Keep local cgroup selectors local.

Both clients use existing per-instance credentials and request conventions.
Use JSON files for writes and a target query for preview. Require an explicit
delete confirmation for automation. Keep errors actionable without echoing
tokens. Verify the saved profile and fresh device samples independently.

## Client contract

Both clients take an explicit `--instance`. Authentication uses the existing
instance login and an operator-approved scope. The server retains the
configuration pipeline's distinction between read and write credentials.
The scope alone never authorizes a user. Limit preview to a count so the
new scope cannot read arbitrary device records.

| Operation after `sysmon profile` | Method | Path below `/api/admin/sysmon-profiles` |
| --- | --- | --- |
| `list` | GET | collection |
| `show --id ID` | GET | `/ID` |
| `preview --target-query QUERY` | POST | `/preview` |
| `create --file FILE` | POST | collection |
| `update --id ID --file FILE` | PATCH | `/ID` |
| `delete --id ID --yes` | DELETE | `/ID` |

Validate the UUID and command arguments before the request. Accept only a
JSON object for profile writes. Return a nonzero status for denied, invalid
or unavailable operations. A disabled profile can be re-enabled with the
same ID. The CLI can emit JSON without printing credentials.

## One-host acceptance check

Use a synthetic environment with two devices, one for a host and one for
a bundled agent. Preview `in:devices uid:"sr:00000000-0000-4000-8000-000000000001"`.
Verify exactly one match by the same device matching rules the compiler
uses. Save that selector with CPU, memory, disk and network enabled, process
collection disabled and a 30-second interval. Confirm the other device
remains unassigned. Check telemetry by agent and observation time after
configuration delivery, independently of its heartbeat. Patch only the
enabled flag, confirm the interval and selector survived, then remove the
test profile. Test invalid targets, unrelated grants and denied mutations.
