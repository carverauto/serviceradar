## ADDED Requirements

### Requirement: Listener Identity Includes The Network Namespace
Netprobe SHALL identify a listener by its network namespace together with its
address family, protocol, local address and port. Listeners in different network
namespaces SHALL be separate inventory rows even when every other field is equal.

#### Scenario: Two guests listen on the same port
- **GIVEN** two LXC guests on one host each listen on `0.0.0.0:80`
- **WHEN** netprobe publishes its listener inventory
- **THEN** the inventory holds two rows for port 80
- **AND** each row names the process that opened it in its own guest

#### Scenario: Unsupported kernel layout
- **WHEN** netprobe cannot read the socket's network namespace on the running kernel
- **THEN** netprobe reports TCP attribution as unavailable at startup
- **AND** it does not publish listeners with an unknown namespace

### Requirement: Guest Listeners Name Their Guest
Netprobe SHALL report the hypervisor guest that owns a listener when the owning
process runs inside an LXC guest's cgroup, as the guest kind `lxc` and the guest's
VMID. Netprobe SHALL NOT infer the guest from a listener's address.

#### Scenario: Listener opened inside an LXC guest
- **GIVEN** a process in the cgroup of LXC guest 104 opens a TCP listener
- **WHEN** netprobe reports that listener
- **THEN** the entry carries guest kind `lxc` and guest id `104`

#### Scenario: No setting enables guest coverage
- **GIVEN** a netprobe profile with no guest-related setting
- **WHEN** netprobe runs on a host with LXC guests
- **THEN** it reports the guests' listeners with their guest

#### Scenario: Listener opened by a host process
- **WHEN** a process outside any guest cgroup opens a TCP listener
- **THEN** the entry carries no guest

#### Scenario: Guest listeners that predate netprobe
- **GIVEN** an LXC guest has listeners open before netprobe starts
- **WHEN** netprobe completes its startup reconciliation
- **THEN** those listeners are in the inventory with their guest
- **AND** netprobe performs no further walk of procfs socket tables

### Requirement: Guest Listener Snapshots Attach To The Guest Device
The system SHALL attach a guest's listener snapshot to the device of the
virtualization guest identified by the reporting agent's host and the guest's kind
and VMID. The system SHALL drop a guest snapshot it cannot resolve to exactly one
guest device, and SHALL NOT attach it to the host's device or resolve it by
address.

#### Scenario: Guest resolved through the virtualization inventory
- **GIVEN** the reporting agent's device is bound to a virtualization host
- **AND** that host has an LXC guest with VMID 104 linked to a device
- **WHEN** core receives a listener snapshot for guest `lxc` 104 from that agent
- **THEN** the snapshot is stored on the guest's device
- **AND** the host's own listener snapshot is unchanged

#### Scenario: Guest not in the inventory
- **WHEN** core receives a listener snapshot for a VMID with no guest record on that host
- **THEN** the snapshot is dropped
- **AND** a counter records the reason
- **AND** no device is created or modified

#### Scenario: A guest snapshot supersedes only its own predecessor
- **GIVEN** a host reports snapshots for itself and for two guests
- **WHEN** one guest's listeners change
- **THEN** only that guest's stored snapshot is replaced

#### Scenario: A guest that reports for itself
- **GIVEN** a guest's device has its own agent reporting a listener snapshot
- **WHEN** the hypervisor host also reports a snapshot for that guest
- **THEN** the guest's own snapshot is the one shown

### Requirement: Hypervisor Host Lists Guest Listeners By Guest
The device page of a hypervisor host SHALL list the listeners netprobe observed in
its LXC guests, grouped by guest and separate from the host's own listeners. The
grouped list SHALL remain after a guest's listeners are also attached to the
guest's own device.

#### Scenario: Host with two guests
- **GIVEN** a host whose netprobe reports its own listeners and those of LXC guests 104 and 105
- **WHEN** an operator opens the host's process listener tab
- **THEN** the tab shows the host's listeners, and the listeners of 104 and of 105 each under their guest

#### Scenario: Guest that resolves to no device
- **GIVEN** a guest snapshot was dropped because its VMID has no guest record
- **WHEN** an operator opens the host's process listener tab
- **THEN** that guest's listeners are still listed under its VMID

### Requirement: Host-Observed Listeners Are Labelled
The device page SHALL state when a device's process listeners were observed by its
hypervisor host rather than by an agent on the device.

#### Scenario: Guest device without its own netprobe
- **WHEN** an operator opens the process listener tab of an LXC guest's device
- **THEN** the tab shows the guest's listeners
- **AND** it names the hypervisor host that observed them
