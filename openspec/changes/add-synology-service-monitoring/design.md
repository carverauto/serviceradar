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
5. Keep optional container discovery disabled behind a separate explicit
   opt-in and approved read-only source gate. When enabled, container
   candidates reuse the same preview, selection, endpoint approval and
   opt-out flow without coupling to package discovery or SNMPv3 health.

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
first read. Defer the system summary and keep container APIs out of the
first DSM package contract. Many DSM operations share one HTTP path. The
host must bind the API name, method, version and allowed arguments as well
as the URL. A guest cannot choose the authenticated operation or submit an
arbitrary body. Keep discovery separate from a real DSM login and
distinguish a successful HTTP response from a DSM error.

Use the agent's durable producer channel for typed inventory with collection
identity, page bounds and a completion marker. Reuse an existing typed record
if it carries these semantics. Otherwise add a small provider-neutral
service observation contract and register its consumer. Do not encode an
inventory page as a plugin check result or a package as a synthetic device.
Telemetry follows JetStream and the event writer. No direct telemetry writes.

## Optional container discovery (separately gated milestone)

Monitor selected application endpoints regardless of how they are deployed.
Treat Container Manager itself as a DSM package. Its running state cannot
establish the health of a project or any container. Keep DSM package
discovery, SNMPv3 health and independent endpoint checks usable even when
container discovery is unavailable or disabled.

Add optional container discovery as a separately gated milestone requiring
both an approved read-only source and an explicit operator opt-in:

- **Restricted DSM API feasibility**: A restricted non-administrator user
  who can read DSM package state can still receive permission denials on
  both `SYNO.Docker.Container` `list` and `SYNO.Docker.Project` `list`
  even when `SYNO.API.Info` advertises both APIs. Denial must leave
  container discovery unavailable without requesting administrator access,
  changing the narrow package contract or disturbing package, SNMP or
  endpoint checks.
- **Host-side snapshot feasibility**: The current NAS agent runs in a
  container and has no Docker daemon socket. As an alternative to a
  restricted DSM API, this milestone evaluates the design and feasibility
  of a separately assessed, explicitly authorized host-side source
  producing a minimal, sanitized, one-way status snapshot. This evaluation
  must not grant the agent or WASM a Docker socket, silently add
  privileges, open a new listener or introduce a second agent. It is a
  design and feasibility milestone only, not authorization to deploy a
  host helper or change package privileges.
- **Data minimization and redaction**: Never expose raw inspect payloads,
  container logs, filesystem paths, arbitrary labels, sessions,
  credentials, environment variables or commands to the WASM guest,
  persisted inventory, check outputs or telemetry.
- **Inventory and state model**: Any approved read-only source must cover
  both running and stopped services. Use canonical NAS, Compose project
  and service as the stable identity across container recreations when
  available, with container IDs treated as replaceable instances. Group
  replicas and compare running replicas only against an explicit operator
  expectation. Require explicit selection for standalone containers. Keep
  lifecycle state, optional container health and client reachability
  separate from each other and from Container Manager package state.
  Record missing health checks as unknown. Respect intentional stops and
  treat successful one-shot jobs as completed rather than outages. Never
  synthesize an outage, removal or recovery from denied, partial, stale or
  running-only reads, or from a missing project without a complete
  authoritative collection.
- **Shared boundaries**: Reuse the existing provider-neutral service
  inventory, operator preview and selection flow, declarative check target
  resolver, alert policies, API-first JSON and SRQL surfaces, and unified
  credentials model. Do not build a separate container registry or secret
  store.

## Identity and monitoring

Keep the last complete inventory per canonical NAS and source. Each candidate
has a durable ID attached to the NAS, provider and stable service identifier
(package ID for DSM packages, or Compose project/service key or explicit
standalone container identity when gated container discovery is enabled).
Use a distinct service key if one package exposes several services. Name,
version, container ID, status, IP, page order and assignment ID are mutable
attributes. Reconcile device merges through the existing inventory lifecycle.
Never merge candidates solely on a display name.

Separate source observations from operator choices. Only a complete, current
collection can mark a missing entry absent. Denied, partial or failed reads
keep the previous snapshot, mark freshness separately and cannot synthesize
an outage, removal or recovery. For a role-filtered list without a
completeness guarantee, upsert visible records only. Do not infer absence
from an omission or an empty result. A missing package or container never
deletes an operator-owned check or establishes a recovery. Respect deliberate
stops, opt-outs and successful one-shot completions. Record package or
container state only when the approved source actually supplies it. Do not
infer downtime from zero clients.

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

Roll out with collection, container discovery and checks disabled. Keep
optional container discovery behind its separate source gate and explicit
operator opt-in. Use a minimal pack for NAS health and inventory freshness
with links to existing service views. One alert policy owns each condition.
Revoke grants and stop collection when the assignment is disabled. Explicitly
disabling a check stops its dispatch. Keep operator-owned checks and retained
history visible on plugin removal.
