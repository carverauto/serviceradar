# Change: Deliver full gNMIc feature parity in Rust

## Why

[Issue #312](https://github.com/carverauto/serviceradar/issues/312) starts with
read-only streaming collection. Operators also need a migration path for
their existing gNMIc commands, targets, pipelines and deployments. Performance
claims need a reproducible comparison at the same delivery guarantees.

## What Changes

- Extend the [initial collector](../add-gnmi-collector/proposal.md) in stages.
  Keep its managed, read-only interface profile and verified TLS contract.
- Add a Rust CLI, library and collector covering all upstream behavior in the
  [inventory](inventory.md), including writes under separate authorization,
  YANG tools, both dial-out protocols, transformations and external outputs.
- Support standalone, clustered, pipeline and disconnected edge operation.
  Use the existing JetStream-first telemetry path. Require no graph database.
- Require correctness and a decisive performance win in every benchmark
  before claiming parity. Publish failures, incomplete runs and sizing data.
- Deliver multi-platform binaries and a tested migration and operations guide.

## Impact

- New capability `gnmic-compatibility`. Depends on `add-gnmi-collector`.
  No edits to that pending change or its implementation in this proposal.
- Affects the Rust collector, CLI and SDK, control-plane services, API, RBAC,
  credential grants, edge stream provisioning, writer, SRQL, deployment,
  CI, release artifacts and documentation in future changes.
- Device mutation, unverified transport, external egress and executable
  actions remain unavailable through existing read-only assignments.
  Each requires explicit scope and safeguards before implementation.
- This proposal authorizes no deployment, credential migration, database
  change or benchmark claim. See [design](design.md) and [tasks](tasks.md).
