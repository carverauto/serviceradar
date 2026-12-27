## 1. Central endpoint management and ingress

- [x] 1.1 Add Ash endpoint resources, migrations, credential purpose, restricted references, usage links, deletion guards, rotation and redacted audit.
- [ ] 1.2 Register permissions and protect Settings navigation, LiveView, API and resource actions. Exercise direct access with independent permissions.
- [x] 1.3 Build the GitHub wizard, verified ping status, health and sanitized delivery drill-down with Events and pack links.
- [x] 1.4 Implement bounded raw-body ingress, GitHub verification, scope checks, rate limits, filters and dedicated ingress examples.
- [ ] 1.5 Map deployment_status, workflow_run, push, release and pull_request to OCSF. Verify SRQL and matcher field parity, durable PubAck, retry identity and both storage modes.

## 2. GitHub Alerts Solution Pack

- [ ] 2.1 Validate rules-only format 1 through CLI, catalog and guided install. Address only confirmed gaps. Bundle both paused rules, instructions and offline registration.
- [ ] 2.2 Exercise install, explicit activation, upgrade, detach, export and uninstall with separate catalog and rules permissions.
- [ ] 2.3 Drive synthetic signed deliveries through EventWriter and the real rule engine. Verify opening, grouping, recovery, neutral states, missing fields, stale results, concurrent duplicates and independent endpoints.
- [ ] 2.4 Verify installed rule behavior against both telemetry destinations and document notification routing and failed delivery redelivery.

## 3. Agent-hosted placement

- [ ] 3.1 Package and sign the supervised native add-on. Add assignment authorization, binding, scoped expiring credential delivery, rotation, disablement and revision reporting.
- [x] 3.2 Implement durable bounded buffering, RelayRecords, scoped consumer grants, attested assignment validation and common event publication.
- [ ] 3.3 Verify central and edge parity with synthetic inputs, including disconnected restart, full spool, expired lease, revoked assignment, delayed recovery and replay.
- [x] 3.4 Document private ingress, certificate configuration, queued versus persisted status, draining and rollback. Verify no Wasm sandbox changes.

## Verification notes

The CLI validates the GitHub Alerts source and its built archive as a format 1
pack with two rules and no checks or dashboards. The existing stateful rule
resource supports these templates without a format change. The in-memory
reconciler test denies a viewer, installs the shipped pack and verifies that
both rules remain paused after an upgrade.

Synthetic checks cover signature verification, event normalization, matcher
groups, SRQL translation for both backends, agent queue bounds, restart,
relay acknowledgement and expired credentials. An isolated PostgreSQL and
JetStream check exercised the migration, publication outage, retry,
concurrent duplicate delivery and a delayed success. With synthetic encrypted
credentials and minimal supporting tables, the check also exercised Ash
permissions, rotation overlap and retirement, signed pings, applied revision
reports, wrong-agent rejection, revocation, replay and independent endpoints.
The relayed event passed through the EventWriter parser, matched the deployment
rule and retained its normalized fields in the StarRocks row encoder.

Management now goes through one shared web-ng service used by both the
Settings LiveView and an authenticated `/api/admin/webhook-endpoints` API, with
the same permission checks, validation and audit records. Database-free tests
cover the Ash policy matrix for every mutation action, plus service and API
denials, before any read. GitHub dispositions are asserted with the same
synthetic cases on the central normalizer and the agent receiver. That covers
ping without hook_id, unsupported and unsubscribed events, repository and
organization shape, and required workflow and deployment fields. A terminal
delivery without a provider timestamp is stored but never current. The relay
keeps the pull request provider time. A receiver restarted with a full spool
at the record or byte limit accepts configuration, drains, then queues its
revision report.
EventWriter now advances each terminal GitHub group's watermark from consumed
rows with a monotonic upsert before storage and evaluation, and marks older rows
not current. Ingress still checks the watermark at admission, but a success
whose PubAck timed out after JetStream stored it is now ordered by consumption.
The serial engine test drives both orderings through the Events processor and
the real engine with no seeded watermark, and checks that repeated failures
beyond the former 300 second incident gap keep one incident open until a newer
success. Both rules now use a 30 day cooldown, since the engine treats the
cooldown as the incident rollover gap and the Rules editor requires it to be
positive. Deployment outcomes map only failure and error to failure, and
workflow outcomes only failure and timed_out.

A database-backed async integration test,
`test/serviceradar/webhooks/ingress_db_test.exs`, covers several cases with
synthetic credentials. Signed central ingress checks exact bytes, wrong keys,
scope, filtering, accepted duplicates and expired-receipt redelivery. It also
covers rotation overlap and release, disablement, and independent endpoint and
receipt read policies. Through `WebhookRecords` it checks agent lease renewal
reuse, a port change altering the desired revision, no routes or grants
without effective record-relay approval, applied revisions, wrong-agent and
wrong-instance rejection, first-attempt time on a relayed retry, assignment
disablement and package revocation while the assignment stays enabled.
Receipts keep the first attempt's time as the event time and restart their
retention clock on acceptance; no committed test reaches acceptance, because
ingress publication needs a JetStream stream.

Go receiver tests drive `Configure`, the HTTP handler and `RelayRecords` for an
assigned route through grant replacement, revocation with a retained backlog,
restart on the same spool and ordered drain, and reject non-JSON media types.
`go/pkg/agent/addon/manager_test.go` covers supervised drain after paused
acknowledgements with injected credential material; it does not cover
credential replacement, restart or revocation under the supervisor.

Later fixes keep webhook signing keys byte-for-byte on the agent grant path,
retry a failed add-on reconfiguration on each health tick, keep unresolved
receipts for 30 days without letting their own retry remove them, bound central
ingress lock waits and PubAck by one eight second deadline, treat a healthy
webhook backlog report as healthy in the add-on fleet and agent views, reject
null source restrictions, and let Event detail find an older event by id. The
Go supervisor retry test and the database-free web-ng tests run remotely; the
database-backed tests for these cases need the shared CI fixture.

The new Elixir and Go tests in this round have not yet run, because they need
the shared fixture database lifecycle and remote Bazel execution that CI runs.

Unchecked items still need integrated verification. No committed automated test
yet publishes a signed terminal event through a real JetStream stream into an
incident, or drives the supervised add-on process and agent through credential
renewal, disconnection, revocation and drain. The full Settings LiveView
permission matrix is also unexercised. Exercise the Settings permission
matrix, guided install and full incident lifecycle on each storage backend.
Use the release signing process for the add-on and verify an assigned agent
end to end.
