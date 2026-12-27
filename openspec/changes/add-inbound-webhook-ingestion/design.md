## Decisions

### One endpoint, one receiver placement

Use an Ash resource in core for provider, opaque stable endpoint ID, name,
enabled state, receiver placement, credential binding, allowed organizations
and repositories, subscriptions, limits and optional labels. Bind to central
web-ng or one explicit agent assignment. Derive the displayed HTTPS URL from
the configured external base for that placement. A dedicated reverse proxy
can expose only POST /api/webhooks/v1/:id. No management session is needed
on this route. The ID is public routing information.

Reuse the route-scoped raw-body pattern from StreamMetadataWebhookController
without routing through Vantage. Bound reads before buffering or JSON parsing.
Use GitHub's HMAC-SHA256 over the original bytes and constant-time comparison.
GitHub signs the body only. Treat event and delivery headers as routing and
deduplication hints, validate the event shape and enforce scope from the
verified body. Use independent credentials per trust boundary. Only trust
forwarded source addresses from configured proxies.

Introduce a signing credential purpose in the unified credential inventory.
Use a restrictive foreign key to the reusable credential, usage links and
guarded deletion for current and retiring bindings. Rotation permits a
time-limited overlap. Neither placement persists key material in endpoint
configuration. Reject requests when verification material is unavailable.

### One observable event per delivery

Central ingress publishes a bounded OCSF Event Log Activity to the existing
JetStream Events pipeline. Respond 202 after PubAck within GitHub's ten-second
deadline. A verified ping updates setup status without generating an alert.
Distinguish filtered events from failed delivery. GitHub does not automatically
retry failures. Show redelivery guidance alongside sanitized diagnostics.

Use endpoint ID plus X-GitHub-Delivery as the logical identity across retries,
spooling and EventWriter evaluation. Retain accepted identities for at least
24 hours, persist a stable event ID and event time on retries, and use the
existing stateful evaluation ledger. A publish timeout is ambiguous. Retry
with the same identity and never mark an unconfirmed publication accepted.
This is bounded redelivery protection, not a signed freshness guarantee.

Use log_name github.<event> and flat, typed attributes shared by Events,
SRQL and the rule matcher. Reserve provider, endpoint_id, delivery_id,
repository_id, repository, action, outcome and source timestamp for the
adapter. Use strings for external IDs. Keep labels separate. Exclude arbitrary
payloads, commit messages, credentials and HTTP headers from stored events.

| GitHub input | Additional grouping fields | Outcome |
| --- | --- | --- |
| deployment_status | environment from the deployment | failure/error -> failure, success -> success |
| workflow_run completed | workflow_id, head_branch | failure/timed_out -> failure, success -> success |
| push, release, pull_request | ref or revision where present | informational |

Other states remain observable and neutral. Missing grouping fields produce
a diagnostic and cannot join a global incident. Preserve source time when
delayed edge deliveries arrive. Older results cannot reverse a newer state.

### Reuse the catalog and alert engine

PackManifest already accepts stateful_alert_rule, event_rule and zen_rule.
The Proxmox pack demonstrates signal event, attribute_equals, group_by
and match.recovery. Use pack format 1 with rules only, no synthetic check,
plugin dependency, per-install endpoint UUID or secret. Verify the rules-only
path through validation, installation, upgrade and export before extending
any tooling. No change to other packs' activation defaults.

The rules cover all verified GitHub endpoints by default, with separate
incident groups per endpoint. Show this scope in the install preview.
Match provider, event type and normalized outcome. Use the same group for
failure and recovery. A workflow incident tracks branch health across runs,
so run ID belongs in context only. Keep operator notification routing separate.
Use existing managed rule provenance and normal Rules permissions for edits.

### Native receiver at the edge

The Wasm sandbox disallows raw sockets. A supervised native add-on can own
a persistent listener, TLS termination or a trusted local proxy binding,
backpressure, health and a durable spool. A future Wasm mapper could consume
bounded verified fields through a host call without holding secrets or ports.
No Wasm ABI change is required here.

Use the existing record-relay:v1 capability and RelayRecords acknowledgements.
Spool a verified, minimized, versioned provider record (at most 256 KiB).
Respond 202 only after local durable append. The agent acknowledges after
edge spool append. A subject-scoped core consumer of ADDON_RECORDS verifies
attested assignment and endpoint binding, applies the shared event mapper,
publishes to Events and acknowledges only after PubAck. Preserve the relay
message ID contract separately from GitHub delivery identity. Surface invalid
or revoked assignments as rejected records without retry loops.

Use bounded, expiring assignment configuration and scoped credential delivery.
A disconnected agent can accept while its authorization remains valid and
spool space remains. Show last applied revision and pending revocation in
Settings. Stop accepting when the lease expires. Never claim hub ingestion
from local acceptance alone. A public GitHub sender still needs network
reachability to the selected receiver.

## References

- [GitHub signature validation](https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries)
- [GitHub delivery guidance](https://docs.github.com/en/webhooks/using-webhooks/best-practices-for-using-webhooks)
- [Failed deliveries](https://docs.github.com/en/webhooks/using-webhooks/handling-failed-webhook-deliveries)
- [GitHub event payloads](https://docs.github.com/en/webhooks/webhook-events-and-payloads)
- Existing specs: solution-packs-catalog, wasm-plugin-system and native-addon-data-capabilities.
- Related changes: add-plugin-alert-rules uses plugin approval, add-syslog-vendor-profiles
  uses a different rule kind, and add-ansible-integration identifies a future
  private receiver use case. None owns GitHub endpoint provisioning.
