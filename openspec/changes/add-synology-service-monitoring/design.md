# Design

## Operator flow

1. Choose an existing NAS and an agent that can reach it. Show a warning if
   the observer shares the NAS failure domain. A remote agent and a surviving
   control plane are needed to report a complete NAS outage independently.
2. Offer a disabled SNMP profile and explicit service checks. The operator
   chooses an agent, credentials and scope before activation. For optional
   discovery, select a unified DSM credential rule and a trusted HTTPS
   endpoint. Test read access and show supported fields. Describe the package
   list as the account's visible subset, even when its reported total matches
   the response length. Missing visibility never creates a new check.
3. Preview available packages, their reported state and freshness. For each
   eligible service, show a proposed check, approved endpoint, agent,
   interval and alert policy. Missing endpoints require operator review.
   A package can remain inventory-only.
4. Select services, preview the change and apply it once. Reopening the
   preview shows existing selections. New packages remain suggestions.
   Stopping monitoring preserves historical results.

## Collection boundary

Use a signed WASM package with an approved provider descriptor, on-demand
and scheduled execution, and an exact NAS authority. Start with a read-only
compatibility test. Verify package list and status independently for each
tested DSM version and account role. Document unsupported fields. If DSM
requires administrator access, leave that feature unavailable and keep
SNMP independent. Do not fall back to shell access, unverified TLS or a
privileged NAS account.

Use the existing unified credential model. A trusted host adapter owns any
required login, renewal and logout. Only sanitized provider responses reach
the plugin. Verify the existing grant types before selecting one. If a new
adapter is required, bound it to approved read operations and review its
contract before enabling it. Never store passwords or derived sessions in
WASM, assignment parameters, telemetry, logs or fixtures.

Permit only `SYNO.Core.Package` v2 `list` with `additional=["status"]` for the
first read. Defer the system summary. Many DSM operations share
one HTTP path. The host must bind the API name, method, version and allowed
arguments as well as the URL. A guest cannot choose the authenticated
operation or submit an arbitrary body. Keep discovery separate from a real
DSM login and distinguish a successful HTTP response from a DSM error.

Use the agent's durable producer channel for typed inventory with collection
identity, page bounds and a completion marker. Reuse an existing typed record
if it carries these semantics. Otherwise add a small provider-neutral
service observation contract and register its consumer. Do not encode an
inventory page as a plugin check result or a package as a synthetic device.
Telemetry follows JetStream and the event writer. No direct telemetry writes.

## Container services

Monitor selected application endpoints regardless of how they are deployed.
Treat Container Manager itself as a DSM package. Its running state cannot
establish the health of a project or any container. Do not request Docker
socket access or add a background collector to the SPK.

For a future supported read source, use NAS, Compose project and service
as the stable key, with container IDs as replaceable instances. Group
replicas. Keep lifecycle, Docker health and client reachability separate.
Only compare running replicas to an explicit expectation. Successful
one-shot jobs are complete. A missing health check leaves health unknown.
Never infer that a service was removed from a missing project or a list
of running containers. Require explicit selection for standalone containers.

## Identity and monitoring

Keep the last complete inventory per canonical NAS and source. Each candidate
has a durable ID attached to the NAS, provider and stable package identifier.
Use a distinct service key if one package exposes several services. Name,
version, status, IP, page order and assignment ID are mutable attributes.
Reconcile device merges through the existing inventory lifecycle. Never
merge candidates solely on a display name.

Separate source observations from operator choices. Only a complete, current
collection can mark a missing entry absent. Partial or failed reads keep the
previous snapshot, mark freshness separately and cannot clear an alert.
For a role-filtered list without a completeness guarantee, upsert visible
records only. Do not infer absence from an omission or an empty result.
A missing package never deletes an operator-owned check or establishes a
recovery. Respect deliberate stops and opt-outs. Record package state only
when DSM actually supplies it. Do not infer downtime from zero clients.

Use the existing declarative check and its schedule as the monitoring policy.
Use explicit service target IDs for the first release. Resolve selected IDs
from trusted records in both assignment compilation and evaluation. Preserve
existing static bindings via a distinct persisted binding discriminator.
Resolve agent scope, endpoint, allowed port and credential policy on the
server. Browser edits to a preview and provider metadata cannot expand
authority. Endpoint changes require reapproval. A stale approval must fail
without modifying the old selection.

Do not silently interpret an unsupported selector as an empty target list.
Return an explicit diagnostic and preserve previous state on failed lookup.
Use the existing check/target identity for results, service state, OCSF
transitions and cooldowns. Keep credentials for a service check independent
of the DSM inventory credential.

## Control plane and rollout

Expose list, preview, apply and disable through authenticated, permission-
checked JSON operations backed by one domain service. Reuse existing
authorization, audit, check validation and assignment invalidation. Scope
the device page and API identically. Expose target identity, device link,
source, freshness and selection state to SRQL with matching permissions.
Preserve the historical meaning of the monitored-services dashboard view.

Roll out with collection and checks disabled. Use a minimal pack for NAS
health and inventory freshness with links to existing service views. One
alert policy owns each condition. Revoke grants and stop collection when
the assignment is disabled. Explicitly disabling a check stops its dispatch.
Keep operator-owned checks and retained history visible on plugin removal.
