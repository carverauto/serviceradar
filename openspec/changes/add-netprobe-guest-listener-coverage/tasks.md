## 1. Phase 1: complete, guest-labelled listeners on the host
- [ ] 1.1 Add the socket network namespace to the eBPF flow record; bump the record version; extend the kernel layout check
- [ ] 1.2 Key the listener inventory on network namespace
- [ ] 1.3 Extract LXC guest identity from the cgroup path; add guest kind and id to `ProcessSnapshotEntry`
- [ ] 1.4 Read each guest namespace's socket table in the startup reconciliation
- [ ] 1.5 Group the device page's process listeners by guest on a hypervisor host
- [ ] 1.6 Real-kernel test: two listeners on the same port in two network namespaces are two rows with distinct owners
- [ ] 1.7 Stack-depth test and real-kernel load on both tracepoint layouts

## 2. Phase 2: listeners on the guest's own device
- [ ] 2.1 Publish one snapshot per guest beside the host snapshot, which keeps its guest-labelled entries; carry the guest subject in `ProcessSnapshotBatch`; scope supersession per guest
- [ ] 2.2 Resolve a guest subject through the virtualization inventory in the process decoder; drop and count every ambiguity
- [ ] 2.3 Prefer a guest's own snapshot over a host-observed one
- [ ] 2.4 Show the observing host on a guest's process listener tab
- [ ] 2.5 Core tests: resolved guest, unknown VMID, host with two virtualization hosts, no Proxmox integration
- [ ] 2.6 Verify on a Proxmox node with two LXC guests listening on the same port: each guest's device shows its own listeners, and the node still shows both grouped by guest

## 3. Release
- [ ] 3.1 Bump the netprobe add-on version
- [ ] 3.2 Document guest coverage and its limits in `docs/docs/netprobe.md`
