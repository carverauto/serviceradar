# ServiceRadar netprobe eBPF programs

This crate contains the kernel-side programs for Phase 3 host flow attribution.
It is intentionally isolated from the userspace `serviceradar-netprobe` crate:
the loader, map pinning, and procfs correlation are implemented by later Phase 3
tasks.

Programs:

- `netprobe_tc_ingress`: TC ingress classifier for flow-table accounting. It
  never redirects and always returns `TC_ACT_OK`. It also emits TCP SYN option
  signatures from verifier-bounds-checked packet loads, avoiding kernel
  `struct sk_buff` layout offsets.
- `netprobe_tc_egress`: TC egress classifier with the same canonical flow-table
  behavior for reverse-direction traffic; it also always returns `TC_ACT_OK`.
- `netprobe_xdp_ingress`: XDP program attached only to dedicated or mirror
  capture interfaces, never to an interface carrying the host default route or
  to any lower device (VLAN parent, bond slave) beneath one. It redirects
  frames of an allowlisted interface whose `rx_queue_index` is below that
  interface's `xsk_queue_count` into the AF_XDP socket registered in
  `xsk_sockets` at the interface's `xsk_slot_bases` entry plus that queue, so
  queues of different interfaces never share a slot. Frames from other
  interfaces or queues, or without a registered socket, pass to the kernel
  stack.
- `netprobe_tc_packet_tap`: tail-call target (slot 1 of `tc_tail_calls`) for
  default-route interfaces carrying `INTERFACE_FLAG_TC_TAP`. Emits bounded
  `PacketTapMeta || packet_bytes` samples (up to 2048 bytes) for L4
  payload-bearing TCP/UDP packets to the unpinned `packet_tap` perf event array,
  gated by a per-flow budget, and always returns `TC_ACT_OK`. The budget is
  counted per CPU in the kernel-owned `packet_tap_budget` map, so no claim
  races another CPU and the first payload packet of a flow on each CPU is
  always sampled, even with `redirect_budget = 1`. A flow therefore emits at
  most `redirect_budget` samples per CPU that handles it (up to
  `redirect_budget` times the CPU count in total). Non-initial IPv4 fragments
  are skipped.
- `tcp_connect`: kprobe for outbound TCP connect attempts.
- `inet_csk_accept`: kretprobe for accepted inbound TCP sockets.
- `inet_csk_listen_start`: kprobe that records the process opening a TCP
  listener. It is the only owner source for a socket that never connects or
  accepts, so the listener inventory depends on it.
- `tcp_close`: kprobe for TCP socket close.
- `udp_sendmsg`: kprobe for outbound UDP sends.
- `udp_recvmsg`: kprobe for inbound UDP receives.
- `inet_sock_set_state`: `sock/inet_sock_set_state` tracepoint backfill with
  the socket tuple fields exported by the kernel tracepoint.

Events are emitted to the `flow_events` ring buffer. The userspace loader should
pin maps under `/sys/fs/bpf/serviceradar/netprobe/` and consume
`FlowAttributionRecord` by version.

Socket lifecycle hooks also refresh the pinned `process_info` map keyed by TGID.
The `sock/inet_sock_set_state` tracepoint backfill has the full 5-tuple and
populates the pinned `flow_to_pid` map for later userspace joins.

Pinned map capacity bounds are explicit in the eBPF object:

- `flow_table`: 65,536 LRU entries per interface slot, with 16 interface slots
  in the object default. The Phase 3 loader should override `max_entries` before
  load to `65,536 * allowlisted_interface_count` once the allowlist is known.
- `flow_to_pid`: 1,048,576 LRU entry object ceiling; overridden by the userspace
  loader (`ebpf_loader.rs`) to 65,536 entries by default (configurable via
  `flow_to_pid_max_entries`, `--flow-to-pid-max-entries`, or
  `SERVICERADAR_NETPROBE_FLOW_TO_PID_MAX_ENTRIES`; `0` selects the default,
  values above 1,048,576 are clamped).
- `socket_to_pid`: 1,048,576 LRU entry object ceiling; overridden by the
  userspace loader (`ebpf_loader.rs`) to 65,536 entries by default
  (configurable via `socket_to_pid_max_entries`, `--socket-to-pid-max-entries`,
  or `SERVICERADAR_NETPROBE_SOCKET_TO_PID_MAX_ENTRIES`; `0` selects the default,
  values above 1,048,576 are clamped).
- `process_info`: 8,192 hash entries.
- `interface_allowlist`: 1,024 hash entries.
- `packet_tap_budget`: unpinned, 16,384 per-CPU LRU entries keyed like
  `flow_table`. Only the kernel writes it; an evicted flow starts a fresh
  budget.

The userspace startup path creates `/sys/fs/bpf/serviceradar/netprobe` and
chmods both `/sys/fs/bpf/serviceradar` and the `netprobe` leaf to mode `0700`
before privilege drop. The later loader work pins these maps under that
directory.

TCP SYN signatures are emitted to the `tcp_syn_signatures` ring buffer for the
one-minor-version migration window and to the license-clean `p0f_signatures`
ring buffer for the in-tree p0f matcher. The p0f record carries the canonical
5-tuple plus `source_endpoint` so userspace can preserve which endpoint sent the
SYN after canonicalization. It also carries the kprobe-encoded p0f string,
observed timestamp, and ABI version.

The `flow_table` key is `(interface_index, canonical 5-tuple)` so flow-cache
pressure is scoped to the interface that owns the TC attachment. The `flow_to_pid`
map remains keyed by canonical 5-tuple alone so socket-layer kprobes and TC
programs can join without an unavailable ifindex. Canonical 5-tuples place the
lexicographically smaller endpoint first, so both directions of a connection
share one logical flow; `FlowPidRecord.local_endpoint` preserves which canonical
endpoint belongs to the local process. Userspace DPI classification is
recorded in `flow_table.classified_as`; zero means the flow is unclassified.
Packet delivery to userspace never happens from TC: AF_XDP delivery comes only
from `netprobe_xdp_ingress` on dedicated interfaces, keyed by `rx_queue_index`
because a flow hash cannot choose the queue the kernel delivers on, and
default-route interfaces are sampled by `netprobe_tc_packet_tap`, which only
copies packets to `packet_tap`.

`include/vmlinux.h` is generated from Ubuntu 20.04 `5.8.0-23-generic` BTF, the
earliest supported kernel floor for the Phase 3 CO-RE work. See the
"Netprobe eBPF BTF header" section in the repository `BUILD.md` for the
regeneration procedure and source checksum.
