## ADDED Requirements
### Requirement: Device Cgroup Resource View
The web UI SHALL expose per-device cgroup or tenant resource usage when cgroup-v2 metrics are available.

#### Scenario: Cgroup metrics available
- **WHEN** a device has recent cgroup-v2 metrics
- **THEN** the device detail page shows a cgroup or tenant resource table with CPU, memory, process, and IO usage
- **AND** the table scopes labels to the current device so untrusted tenant or cgroup names are not presented as global identities

#### Scenario: No cgroup metrics
- **WHEN** a device has no cgroup-v2 metrics
- **THEN** the device detail page keeps the cgroup section empty or hidden without blocking the rest of the page from loading

### Requirement: Device workload metric API
The product SHALL expose the same bounded workload summary to Device Details and authenticated HTTP clients.

#### Scenario: Read the current workloads
- **WHEN** a caller with device and metric read permission requests a visible device's workloads
- **THEN** the result contains recent CPU usage in cores, task count, memory bytes and disk throughput where available
- **AND** a counter reset or stale pair has an unavailable rate
- **AND** the response never combines samples from different devices, agents or partitions

#### Scenario: Metric or device access missing
- **WHEN** the caller lacks either required permission
- **THEN** the server refuses the request before returning workload data
