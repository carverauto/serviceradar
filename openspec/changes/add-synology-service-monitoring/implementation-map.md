# Service monitoring implementation map

Source audit of staging at `9280a7db33`. These are code paths and existing
test locations, not a live acceptance report. Task references refer to
[the earlier proposal](../add-service-oriented-plugin-monitoring/tasks.md).
Its checklist predates declarative checks. Keep unverified items open.

| Earlier tasks | Reuse today | Missing or narrower than requested |
| --- | --- | --- |
| 1.1-1.4 | `Monitoring.ServiceCheck` stores scheduled checks. `DeclarativeCheckInstance` keys state by check and target. `ServiceStateProjector` and SRQL already expose results. | Neither a check nor an observed state is a candidate without a check. Preserve an identity before the first result. Groups and historical backfill are separate work. |
| 2.1-2.2 | `Plugins.Manifest` validates integration descriptors, alert rules and SNMP requirements. | A versioned catalog of arbitrary plugin check descriptors is a separate capability. Start with existing check templates. |
| 2.3-2.4 | `AssignmentCompiler` builds agent batches and allowlists for the declarative runner. `EdgeResultIngestor` handles per-target observations. | Both compiler and evaluator need the same production lookup for selected targets. Generic plugin service identity is per assignment, not per DSM package. |
| 3.1-3.4 | Declarative credential bindings, `CredentialResolver` and `SecretBroker` support scoped grants. | Establish DSM permissions and a trusted authentication lifecycle first. HTTP credential injection alone does not establish DSM session support. General override precedence remains separate. |
| 4.1-4.3 | Existing plugin SDKs and the Go declarative runner support the current contracts. | General descriptor parity is outside this first slice. Extend a shared wire contract only if existing typed inventory cannot represent service evidence. |
| 5.1-5.5 | Existing services list/detail, declarative check editor, test run, API and import/export flows. | Add device-scoped candidate review, selection and idempotent activation. Check document import is different from bulk service import. |
| 6.1-6.4 | `VerdictEventWriter` produces transitions. `AlertRuleSync` groups by check slug and target key. The service availability NOC dashboard and Proxmox monitoring pack exist. | Verify the emitted data reaches the desired views. Add DSM-specific content and test independent alerts. Do not duplicate the NOC dashboard. |
| 7.2-7.4 | Existing declarative, SNMP catalog, WASM runtime and web controller tests provide fixtures and entry points. | Exercise the real resolver, permission failures, two NAS services, stale inventory, and recovery without an injected target loader. |

## Evidence for the first change

Paths below are relative to `elixir/serviceradar_core/lib/serviceradar`
unless rooted at the repository.

- `declarative_checks/schema_validator.ex` accepts target IDs or a selector.
  In `assignment_compiler.ex` and `evaluation.ex`, both default paths map
  IDs to the same binding-level host, port and URL. A selector alone returns
  no targets there. The evaluator prunes departed instances after resolution.
  A lookup failure must never be treated as authoritative empty membership.
- The test in `elixir/serviceradar_core/test/serviceradar/declarative_checks/assignment_compiler_and_edge_ingestor_test.exs`
  injects `service_targets_loader`. It does not prove a real inventory lookup.
- `rust/srql/src/query/dashboard_service_views.rs` derives
  `in:monitored_services` from `platform.service_status`. Preserve those
  read semantics. A status-derived hostname is not authority to dispatch.
- `observability/service_state_registry/plugin_service_identity.ex` uses
  plugin package and assignment identities. Keep collector availability
  separate from each monitored service.
- `plugins/snmp_requirement_catalog.ex` creates disabled profiles at approval.
  `elixir/serviceradar_core/priv/solution_packs/proxmox-monitoring` demonstrates
  checks over provider observations without extra provider credentials.
- The HTTP grant in `plugins/integration_descriptor.ex` limits hosts, ports,
  paths and HTTP methods. `go/pkg/agent/plugin_runtime_http.go` returns
  response data to the guest. Form injection alone cannot protect DSM
  sessions or restrict an operation dispatched through a common CGI path.
- `go/pkg/agent/plugin_runtime_inventory.go` accepts camera descriptors
  through `emit_inventory_batch`. DSM packages (and, in the separately gated
  container milestone, minimal sanitized container service summaries) need a
  provider-neutral typed record rather than raw provider or inspect payloads.
- The native `rust/workload-identity/src/lib.rs` Docker backend uses a local
  runtime socket. Its list filters to running containers and its inspection
  state reads the PID. It can supply identity where already deployed. It
  cannot establish stopped, unhealthy or successfully completed services. On
  Synology, the current NAS agent is containerized and has no Docker daemon
  socket; do not grant the agent or WASM socket access. Any host-side
  minimal sanitized one-way status snapshot alternative is limited to
  separate design and feasibility assessment and does not authorize helper
  deployment, SPK privilege changes, a new listener or a second agent.

## Boundaries with pending changes

- [Service-oriented monitoring](../add-service-oriented-plugin-monitoring/design.md)
  owns the broader target model. Use one service identity and one set of
  check instances across DSM packages and separately gated container
  candidates. Do not create a Synology-only or container-only service
  registry.
- [Row targets](../add-declarative-check-row-targets/proposal.md) cover
  evaluating rows of telemetry, not granting access to endpoints. A disk
  or an installed package is not automatically a network check target.
- [External inventory](../add-external-inventory-wasm-plugin-contract/proposal.md)
  owns collection scheduling, typed transport and activation.
  [Plugin SNMP requirements](../add-plugin-snmp-requirements/proposal.md)
  owns profile creation. Reuse both lifecycles.
