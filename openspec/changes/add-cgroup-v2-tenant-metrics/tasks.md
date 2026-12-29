## 1. Collector and Configuration
- [x] 1.1 Add sysmon configuration for cgroup-v2 collection roots, include filters, exclude filters, and safe defaults.
- [x] 1.2 Implement cgroup-v2 filesystem discovery with runtime support detection and permission-aware errors.
- [x] 1.3 Read `cpu.stat`, `memory.current`, `memory.stat`, `pids.current`, and `io.stat` for configured cgroups.
- [x] 1.4 Derive stable per-cgroup reset anchors from kernel cgroup identifiers or filesystem inode/ctime metadata.

## 2. Metric Contract
- [x] 2.1 Publish cgroup metrics through the unified JetStream metric event envelope.
- [x] 2.2 Attach the observed cgroup path, slice, container and Kubernetes pod UID when available. Explicit account mapping remains deferred.
- [x] 2.3 Mark cumulative cgroup counters with monotonic counter semantics from `add-monotonic-counter-metric-semantics`.
- [x] 2.4 Ensure event_writer persists cgroup attributes without adding source-specific metric tables.

## 3. Product Surfaces
- [x] 3.1 Add SRQL examples or saved queries for per-device cgroup CPU, memory, process, and IO usage.
- [x] 3.2 Add a device detail table for recent cgroup or tenant resource usage when cgroup metrics exist.
- [x] 3.3 Keep tenant/cgroup labels scoped to the attested device and avoid treating them as authorization identities.

## 4. Validation
- [x] 4.1 Add sysmon unit tests with synthetic cgroup-v2 fixture files.
- [x] 4.2 Add reset-anchor tests for cgroup recreation without host reboot.
- [x] 4.3 Add ingestion tests proving cgroup metrics share the same persisted shape as host and plugin metrics.
- [x] 4.4 Add UI tests for empty-state and populated per-cgroup tables.

## 5. Docker compatibility
- [x] 5.1 Read fresh, bounded Docker resource snapshots through sysmon and enforce one source per node.
- [x] 5.2 Publish one-shot stats in the native Workload Identity add-on, independently of inventory (companion PR #8135).
- [x] 5.3 Exercise running, stopped, restarted and unavailable containers with synthetic socket responses (companion PR #8135).
