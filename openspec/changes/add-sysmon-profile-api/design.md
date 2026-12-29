## Decisions

Use the authenticated admin pipeline and require `settings.sysmon_profiles.manage`
in addition to the caller's existing Ash policies. Keep one shared boundary for
enforceable target validation, compiler-parity device matching and change
notification across the API and settings UI. Allow only the six method and path
pairs for the new grant. Do not grant general SRQL or other settings access.

Return JSON under `data`. PATCH changes only supplied fields. Reject unknown
fields and invalid values. Share one `devices`-only selector validator across
preview, profile creation, `target_query` updates and enabling a profile
(`enabled: true`) through both the API and settings UI (disabling or deleting
an existing profile remains allowed). Every non-empty selector MUST target
`devices` only and contain only restrictions the Sysmon compiler's device
matcher can enforce: reject wrong-entity queries (such as `in:agents` or an
overriding `in:` clause), time-filtered or time-only selectors (such as
`in:devices time:last_24h`), unsupported filter fields, operators or values, and
result-shaping controls (`limit:`, `stats:`, `rollup_stats:`, `bucket:`,
`downsample:`, `other:`). Preserve only explicit `in:devices` (with no
unenforced clauses) as a deliberate fleet-wide target.

POST to the collection's `preview` route accepts a device target query and
returns its match count without saving, evaluated by the same `devices`-only
matcher rules the Sysmon compiler uses rather than a broader SRQL engine that
evaluates clauses the compiler ignores. A match count describes targeting, not
winning priority or successful telemetry. Reject empty or blank previews so an
empty preview never means all devices; an unset or empty `target_query` on a
profile matches no devices. Keep local cgroup selectors local.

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
or unavailable operations. A disabled profile with an enforceable selector (or
no target query) can be re-enabled with the same ID. The CLI can emit JSON
without printing credentials.

## One-host acceptance check

Use two synthetic devices with distinct UIDs for a native NAS host and its
bundled agent. Preview `in:devices uid:"sr:00000000-0000-4000-8000-000000000001"`
using the host UID and expect a count of one. In the shared service test,
compare the matched UIDs before preview reduces them to a count. Both preview
and the Sysmon compiler must match only the host UID.
Save that selector with CPU, memory, disk and
network enabled, process collection disabled and a 30-second interval. Confirm
the bundled agent device remains unassigned. Check telemetry by agent and
observation time after configuration delivery, independently of its heartbeat.
Patch only the enabled flag, confirm the interval and selector survived, then
remove the test profile. Verify explicit `in:devices` remains accepted for
deliberate fleet targeting, and verify negative selector cases (unsupported
filters, time-only and time-filtered selectors such as `in:devices time:last_24h`,
wrong-entity queries such as `in:agents`, empty previews and re-enabling a
profile with an unenforceable selector) are rejected across API and settings UI
without persisting changes or opting in unrelated devices. Test unrelated
grants and denied mutations.
