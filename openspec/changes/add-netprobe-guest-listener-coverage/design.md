## Context
Netprobe attributes sockets to processes from kernel events on the host where it
runs. An LXC guest's processes are ordinary host processes in their own
namespaces and cgroup, so those events already include them. The listener
inventory is keyed and published as if every listener belonged to one machine.

Device identity for hypervisor guests has failed before in this codebase by
attaching evidence to the wrong record (`prevent-multi-guest-device-records`,
`add-distinct-guest-identity-merge-guard`). This design treats a wrong attachment
as worse than a missing listing.

## Goals / Non-Goals
- Goals: a Proxmox node's netprobe reports the listeners of its LXC guests,
  complete, attributed to the right guest, and shown on that guest's device.
- Non-Goals: QEMU guests; UDP listeners; running netprobe inside a container;
  changing how flow attributions are stored; Kubernetes pod-to-device routing.

## Decisions

### D1. Network namespace is part of listener identity
The eBPF record gains the socket's network namespace inode
(`sk->__sk_common.skc_net.net->ns.inum`), and `SocketInventoryKey` gains the same
field. Reading it needs one more field offset in the kernel layout check that
already gates the socket-common reads; an unsupported layout fails startup as it
does today, it does not fall back to a namespace of zero.

Alternative considered: derive the namespace in userspace from
`/proc/<pid>/ns/net`. Rejected: the owner process can be gone by the time the
record is drained, and it adds a procfs read per listen event.

### D2. Guest identity comes from the cgroup, never from an address
A process whose cgroup path contains `/lxc/<vmid>/` is reported with guest kind
`lxc` and that VMID. The existing `container_id` field keeps its meaning (a CRI
container id) and is not overloaded. Addresses are not used: guest listeners are
usually bound to the wildcard address, and an address match is exactly the
evidence that produced multi-guest records before.

### D3. One snapshot per subject
Netprobe publishes one snapshot for the host and one per guest. The host snapshot
holds the host's own listeners and every guest's, each guest entry labelled with
its guest (D8); a guest snapshot holds that guest's listeners only. `ProcessSnapshotBatch` carries the guest kind and id next to
`subject_ip`, and the supersession scope is the host subject plus the guest, so a
guest's snapshot replaces only that guest's previous one. A guest whose last
listener closes publishes an empty snapshot once.

Phase 1 stops short of this: the host snapshot only.

### D4. Core resolves the guest through the virtualization inventory
The decoder resolves a guest subject in three steps: the device for the agent host
(as today), the `VirtualizationHost` bound to that device, the `VirtualizationGuest`
of kind `lxc` with that VMID on that host. The guest's device is the target.

Any step that does not produce exactly one answer drops the snapshot and counts
the reason: no Proxmox integration, a guest not inventoried yet, a host device
bound to two virtualization hosts. There is no fallback to the host's device and
no fallback to an address. The decoder stays enrichment-only: it never creates a
device.

### D5. A guest that reports for itself wins
If the guest's device has its own agent reporting a process snapshot, that
snapshot is the listing and the host-observed one is ignored for that device.
Today no containerized agent can report one, so this only fixes the precedence in
advance.

### D6. Startup reconciliation reads each guest's socket table once
The startup read walks processes once, groups them by network namespace, and reads
`/proc/<pid>/net/tcp{,6}` for one process per namespace. This stays inside the
existing rule: one reconciliation at startup, events afterwards, no recurring
procfs walk.

### D7. Guest coverage is always on
There is no profile setting. Wherever netprobe runs on a host with LXC guests it
reports their listeners. Coverage adds no probe and no recurring work, a host
without guests is unaffected, and a switch would only be something to leave off.
Decided by the product owner on 2026-12-26.

### D8. The host keeps its grouped view
The Proxmox node's device page lists guest listeners grouped by guest in every
phase, not only until phase 2 lands. The host snapshot therefore keeps its
guest-labelled entries after guests get snapshots of their own. The view answers
"what is listening on this hypervisor" in one place, and it is the only place a
guest shows up when D4 cannot resolve it to a device. Decided by the product owner
on 2026-12-26.

## Risks / Trade-offs
- **Wrong attachment.** Mitigated by D2 and D4: identity is the VMID under a
  specific host, and every ambiguity drops.
- **eBPF record change.** The record struct and version change, and the entry
  programs share a 512-byte stack budget that has been exceeded before. The
  namespace read happens in the emitters that already read the socket; the static
  stack-depth test and the real-kernel test gate it on both tracepoint layouts.
- **Visibility.** A host operator sees redacted command lines of guest processes.
  A Proxmox node's root already can; the same redaction as host processes applies.
- **VMID reuse.** A destroyed guest's VMID can be reassigned. The guest record in
  the virtualization inventory is the authority; a snapshot for a VMID with no live
  guest record drops.

## Migration Plan
Additive. Old agents and old netprobe versions keep sending one host snapshot with
no guest fields, which decodes as today. No data migration.

## Open Questions
None. The two questions this section held are settled as D7 and D8.
