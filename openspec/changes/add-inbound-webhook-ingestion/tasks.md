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

Unchecked items still need integrated verification. Exercise the Settings
permission matrix, guided install and full incident lifecycle on each storage
backend. Use the release signing process for the add-on and verify an assigned
agent through credential renewal, disconnection, revocation and drain.
