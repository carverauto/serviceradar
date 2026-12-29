## ADDED Requirements
### Requirement: Cgroup-v2 Resource Metrics
The sysmon library SHALL collect configured cgroup-v2 resource metrics and publish them as unified metric events associated with the attested host device.

#### Scenario: Collect cgroup-v2 resource usage
- **WHEN** cgroup-v2 collection is enabled for a host with readable cgroup files
- **THEN** sysmon emits CPU, memory, process, and IO metrics for matching cgroups through the unified metric event envelope
- **AND** each metric includes cgroup identity attributes such as path, slice, tenant or account label, container metadata, and Kubernetes metadata when available

#### Scenario: Host without cgroup-v2 support
- **WHEN** cgroup-v2 collection is enabled on a host without a mounted cgroup-v2 hierarchy
- **THEN** sysmon reports the unsupported state without failing unrelated host metric collection

### Requirement: Per-Cgroup Reset Anchors
The sysmon library SHALL attach reset anchors to cumulative cgroup counters that identify the cgroup instance, not just the host boot instance.

#### Scenario: Cgroup recreated without reboot
- **WHEN** a cgroup path is deleted and recreated while the host remains online
- **THEN** sysmon emits a new reset anchor for counters from the recreated cgroup
- **AND** downstream consumers treat subsequent lower counter values as a reset rather than a wrap

### Requirement: Docker workload measurements on older Linux hosts
The agent SHALL accept bounded, fresh workload observations from the optional native Workload Identity collector through the same sysmon metrics contract without granting the agent Docker socket access.

#### Scenario: Docker status collector on a cgroup-v1 host
- **WHEN** the operator enables resource collection in Docker status mode and sysmon is active
- **THEN** the add-on samples running containers and reports only supported measurements
- **AND** it keeps resource counters separate from identity snapshots
- **AND** a missing stats response does not remove container inventory or report zero usage

#### Scenario: Source selection and restart
- **WHEN** a workload snapshot is stale, repeated, malformed or the node explicitly selects the cgroup-v2 collector
- **THEN** the agent omits the Docker measurements and continues ordinary host sampling
- **AND** a new start time on the same container ID begins a new rate baseline
