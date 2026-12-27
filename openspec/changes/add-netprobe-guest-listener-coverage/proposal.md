# Change: A Proxmox host's netprobe covers its LXC guests

## Why
Netprobe is not assigned to an agent that runs inside a container. The agent
reports that it cannot host systemd-supervised add-ons, and the netprobe profile
skips it for a missing capability. An LXC guest therefore has no process listener
inventory of its own, whether or not it runs an agent.

The guest does not need one. An LXC guest shares its host's kernel, so the
netprobe on the Proxmox node already receives every socket event the guest's
processes cause. Two things stop that from being useful today:

1. **The listener key has no network namespace.** A listener is keyed by address
   family, protocol, local address and port. Two guests that each listen on
   `0.0.0.0:80` are one row, and the last one observed owns it. The same collision
   already loses Kubernetes pods that listen on a common port.
2. **A guest's listeners belong to the host.** The snapshot has one subject, the
   agent host. A guest's listeners, when they survive the collision, are listed on
   the Proxmox node's device as if the node ran them. The only container identity
   netprobe extracts is a 32 or 64 character hex id, which an LXC cgroup path
   (`/lxc/<vmid>/...`) does not contain.

QEMU guests are out of scope. A virtual machine runs its own kernel, the host sees
none of its sockets, and it gets coverage by running an agent of its own.

## What Changes
- **Network namespace becomes part of a listener's identity.** The eBPF flow
  record carries the socket's network namespace, and the listener inventory keys on
  it. Listeners in different namespaces never share a row.
- **Netprobe names the guest that owns a listener.** A process inside an LXC
  cgroup is reported with guest kind `lxc` and the guest's VMID. No address is
  consulted to decide which guest a listener belongs to.
- **Startup reconciliation covers guest namespaces.** The one startup read that
  seeds the inventory reads each guest's own socket table, so a guest's listeners
  are present without waiting for the guest to restart a service.
- **One snapshot per subject.** Netprobe publishes the host's listeners and, apart
  from them, one snapshot for each guest, each superseding only its own
  predecessor.
- **Core attaches a guest's snapshot to the guest's device.** The subject is
  resolved through the Proxmox inventory: the agent's host device, the
  virtualization host bound to it, and the LXC guest with that VMID. A snapshot
  whose guest cannot be resolved is dropped and counted. It is never attached to
  the host's device and never matched by address.
- **The device page shows who observed the listeners.** A guest's process listener
  tab states that the listing came from its hypervisor host.

The work is staged so the cheaper half ships on its own:

| Phase | Result | Touches |
| --- | --- | --- |
| 1 | Guest listeners are complete and labelled with their guest, listed on the Proxmox node's device grouped by guest | eBPF record, netprobe, proto, device page |
| 2 | Each guest's listeners also appear on the guest's own device; the node keeps its grouped list | netprobe snapshot fan-out, agent, core decoder and resolution, device page |

Phase 1 needs no identity resolution and is useful alone. Phase 2 is where the
device-identity risk is, and it can be declined without losing phase 1.

## Impact
- Affected specs: `host-network-visibility`
- Affected code:
  - `rust/netprobe/ebpf` (flow record gains a network namespace field; record
    version bump), `rust/netprobe/src/attribution.rs` (inventory key, guest
    identity, startup reconciliation, per-subject snapshots),
    `rust/netprobe/src/addon_service.rs`
  - `proto/agent/netprobe/v1/netprobe.proto` (`ProcessSnapshotEntry` guest fields,
    `ProcessSnapshotBatch` guest subject) and generated Go and Elixir
  - `elixir/serviceradar_core` process decoder and its subject resolution
  - `elixir/web-ng` device process listener tab
- Depends on the listener inventory fix in netprobe 0.2.83, which restores
  the listener inventory this change extends.
- Not affected: flow attribution storage, QEMU guests, UDP listeners.
