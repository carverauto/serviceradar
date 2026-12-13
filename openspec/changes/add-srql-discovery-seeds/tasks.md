## 1. Target selection
- [x] 1.1 Validate and persist an optional mapper seed selector separately from manual entries, preserving other options.
- [x] 1.2 Resolve all SRQL pages, map agent UIDs to their host devices in batches, enforce partition and lifecycle scope, deduplicate and report exclusions.
- [x] 1.3 Test both entity types, overlapping inputs, ambiguous addresses, failures, empty selections and large results with synthetic fixtures.

## 2. Execution
- [x] 2.1 Compile a named command-only job for query mode without leaking the selector or changing manual scheduling, sweep promotion, recursion or credentials.
- [x] 2.2 Resolve at scheduled execution and Run now. Reconcile a single durable schedule and recheck state on edits, restarts and failures.
- [x] 2.3 Exercise the real command path and credential resolution, including an agent with a different host address and a device with its own credential.

## 3. Settings
- [x] 3.1 Add the query field beside manual targets, a bounded non-mutating preview, actionable errors and a seed source summary.
- [x] 3.2 Verify create, edit, clear, permission checks, empty states and narrow layouts with LiveView and browser tests.

## 4. Acceptance
- [x] 4.1 Document the selector, collector and recursion behavior with synthetic examples.
- [ ] 4.2 Validate the proposal and run focused builds, tests and CI. Verify changing query membership across two runs with isolated fixtures.
