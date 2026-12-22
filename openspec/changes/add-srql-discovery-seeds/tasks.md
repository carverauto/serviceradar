## 1. Target selection
- [x] 1.1 Validate and persist an optional mapper seed selector separately from manual entries, preserving other options.
- [x] 1.2 Resolve all SRQL pages, map agent UIDs to their host devices in batches, enforce partition and lifecycle scope, deduplicate and report exclusions.
- [x] 1.3 Test both entity types, overlapping inputs, ambiguous addresses, failures, empty selections and large results with synthetic fixtures.

## 2. Execution
- [x] 2.1 Compile a named command-only job for query mode without leaking the selector or changing manual scheduling, sweep promotion, recursion or credentials.
- [x] 2.2 Resolve at scheduled execution and Run now. Reconcile a single durable schedule and recheck state on edits, restarts and failures.
- [x] 2.3 Exercise the real command path and credential resolution, including an agent with a different host address and a device with its own credential.
- [x] 2.4 Refresh per-target credentials on the collector in place, and cover timer stability, in-flight isolation and concurrent runs under the race detector.
- [x] 2.5 Recheck manual seeds and interval before dispatch, and key credentials and ownership checks by canonical address.
- [x] 2.6 Bind the configuration push and the command to one control session, compile in a stable order and keep undispatched runs out of the last run time.
- [x] 2.7 Pair each run command with its mapper configuration hash, serialize dispatch per collector and recheck every execution setting.
- [x] 2.8 Invalidate credentials for equivalent alias spellings and query jobs, and check ownership once per selection.
- [x] 2.9 Bound query runs by the collector's encoded result and recheck the job immediately before its configuration is delivered.
- [x] 2.10 Include controller bindings in that check, keep a run's configuration out of the shared cache and record only confirmed deliveries.
- [x] 2.11 Send a replaced configuration again, look up assigned collectors directly and use the scheduled interval for sweep cooldowns.
- [x] 2.12 Resend a configuration superseded before its acknowledgement, count only reported deliveries and name capability and registry errors.
- [x] 2.13 Restore the committed mapper section after a deferred apply, keep scheduled slots fixed and report an unanswered registry.
- [x] 2.14 Report a registry that stops answering before the command is sent, without a second collector lookup.
- [x] 2.15 Record mapper credential use only for a sent configuration, limit only the final seed list and name a job that changed during compilation.
- [x] 2.16 Keep Run now receipts when the command fails, and bound each job's own seed union when credentials are compiled.
- [x] 2.17 Exclude inactive devices from device and agent selections, with a reason in preview.
- [x] 2.18 Exclude a device's known subnet broadcast addresses and stop when subnets cannot be read.
- [x] 2.19 Report a sent configuration without waiting for core to record the push.
- [x] 2.20 Refuse a save built from a changed job, and poll for the full configuration after a deferred apply.
- [x] 2.21 Cover controllers and the manual list read by a direct update in the changed-job check.
- [x] 2.22 Write the credential uses of a sent configuration in batches.

## 3. Settings
- [x] 3.1 Add the query field beside manual targets, a bounded non-mutating preview, actionable errors and a seed source summary.
- [x] 3.2 Verify create, edit, clear, permission checks, empty states and narrow layouts with LiveView and browser tests.
- [x] 3.3 Reconcile manual seeds without replacing unchanged rows, and refuse to clear the query of an enabled job without usable seeds.
- [x] 3.4 Check the manual list and interval when a paused job is enabled without a query, and show safe messages for failed saves.
- [x] 3.5 Preserve the submitted manual order across reorder, insert and removal.
- [x] 3.6 Validate timeout, concurrency, retries and local intervals by the collector's rules.
- [x] 3.7 Let an operator clear a job's collector assignment.
- [x] 3.8 Check the resolved targets on every query save and when a query job is enabled.

## 4. Acceptance
- [x] 4.1 Document the selector, collector and recursion behavior with synthetic examples.
- [ ] 4.2 Validate the proposal and run focused builds, tests and CI. Verify changing query membership across two runs with isolated fixtures.
