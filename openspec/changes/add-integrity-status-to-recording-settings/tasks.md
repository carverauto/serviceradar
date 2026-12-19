## 1. Contract and routes
- [ ] 1.1 Add the `integrity.replies.status.v1.*` subscribe grant for web-ng and the inverse publish grant for the Integrity add-on record in `helm/serviceradar/templates/_nats_static_users.tpl` and `_nats_addon_records.tpl`, reserved from wildcard clients like the coverage routes.
- [ ] 1.2 Mirror the grants in the Go NATS permission tables in `go/pkg/cli`.
- [ ] 1.3 Document the status lookup next to the coverage lookup in the chart's add-on provisioning guidance.

## 2. web-ng
- [ ] 2.1 Add a status lookup client beside `ServiceRadarWebNG.CameraRecordingEvidence` that builds the request, validates reply binding and size, returns an explicit unavailable result for missing or invalid replies, and maps unknown `warnings` and `error_class` values to "other" as defined in design D2.
- [ ] 2.2 Add the read-only Integrity tab to `/settings/recording` (gated by `settings.recording.view`), with async loading, superseded-reply discard, and a visible refresh plus a Refresh action that together issue at most one request per 30 seconds (Refresh disabled, showing when the next check is allowed, until then).
- [ ] 2.3 Render the states in design D5, including stalled sources and the test-profile notice, with no credential inputs.

## 3. Tests
- [ ] 3.1 Reply validation: mismatched schema, profile or digest, oversized reply, warning and error class values outside the design D2 sets rendering as "other", and non-https manage links.
- [ ] 3.2 LiveView: receipt status not enabled in web-ng, healthy, stalled source with a `ready` state, awaiting pairing, and unavailable, using an injected request function.
- [ ] 3.3 Chart: the rendered web-ng and add-on NATS permissions include exactly the new reply routes.

## 4. Dependency
- [ ] 4.1 The Integrity connector answers `integrity.connector.status.v1` and reports stalled sources together with the `append_stalled` warning (design D3). Tracked with the Integrity add-on.
