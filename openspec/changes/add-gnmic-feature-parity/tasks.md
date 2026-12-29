## 1. Reproducible baseline

- [ ] 1.1 Enumerate both [pinned revisions](design.md#context-and-scope) in machine-readable manifests, including every command, alias, local/global option, protocol option, configuration field, processor, input, output, API operation, platform and benchmark subcase. Reconcile with inventory.md and fail CI on unexplained drift.
- [ ] 1.2 Add independent synthetic fixtures, a Rust peer, golden CLI comparisons and protocol oracles for valid and invalid inputs. Establish upstream baselines with the method in benchmarks.md.
- [ ] 1.3 Implement a coverage report with links to code, tests, results and user docs per item. Require explicit review of behavioral or policy conflicts.

## 2. Library and tools

- [ ] 2.1 Implement all RPC options, encodings, extensions, stream modes, deadlines, cancellation and multi-target results in the shared Rust library and CLI. Verify exact protobuf and prototext snapshots, including malformed inputs.
- [ ] 2.2 Implement configuration precedence, completion, prompt, YANG suggestions, path and tree queries, diff, generation, processors, version and upgrade workflows. Cover conflicting sources and unsupported options.
- [ ] 2.3 Deliver credential rules and scoped grants, verified TLS, isolated lab transports, independent read/write permissions, redaction and audited bulk changes through the shared API. Test denied operations and partial outcomes.

## 3. Collector and interoperability

- [ ] 3.1 Implement dynamic loaders, reconciliation, config/state API, cache, locker adapters, gNMI server and proxy, single-instance and clustered pipelines with owner fencing and failure recovery.
- [ ] 3.2 Test embedded gRPC tunnels and Nokia SR OS dial-out independently, including authorization, disconnects and resubscription. Run controlled interoperability tests with approved devices and synthetic data.
- [ ] 3.3 Implement every registered input, output, transformation, plugin and action with bounded work, per-sink isolation and parity tests. Verify required credentials, revocation and permissions.
- [ ] 3.4 Specify and validate the binary arbitrary-path contract, storage limits and replay alongside the native interface metrics path. Demonstrate source-aware agreement across SRQL, the API and interface charts with each store in isolation and graph services absent.
- [ ] 3.5 Provision bounded edge streams and exact permissions, selecting one proven edge-to-hub path without competing paths (reuse `LeafSources` only if proven against empty-hub-history hub restart; otherwise implement a durable per-leaf reader with persisted cursor and commit-before-ack following `add-durable-edge-leaf-delivery`). Verify domain-specific acknowledgements, denial of raw forwarding, empty-hub-history disconnection with continued local publication followed by hub restart and reconnection, deterministic interruption after successful writer commit and before acknowledgement with proof of redelivery, independent source identities with independent store readback confirming exactly one row per expected sample in both StarRocks and CNPG tested independently, saturation and fair recovery under live traffic.

## 4. Qualification and release

- [ ] 4.1 Use Hegel and Criterion, allocation checks and targeted concurrency verification. Apply Loom to shared handoff code and TLA+ when distributed ownership needs a state model. Keep handwritten source and test files near or below 500 lines.
- [ ] 4.2 Run every paired comparison and the full scaling and fault matrix. Publish scripts, manifests, raw synthetic trials, uncertainty, failed cases, sustainable capacity, recovery and calculator.
- [ ] 4.3 Ship tested static artifacts on all reference platforms, installation, upgrades, feature matrix, migration examples, configuration and operations documentation. Verify examples in CI.
- [ ] 4.4 Gate parity on exhaustive passing behavior, safeguards, platform tests, documentation and every competitive benchmark. Record remaining gaps without a parity claim.
