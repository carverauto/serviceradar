# ServiceRadar netprobe eBPF programs

This crate contains the kernel-side programs for Phase 3 host flow attribution.
It is intentionally isolated from the userspace `serviceradar-netprobe` crate:
the loader, map pinning, and procfs correlation are implemented by later Phase 3
tasks.

Programs:

- `netprobe_tc_ingress`: TC ingress classifier for flow-table lookup and
  first-packet AF_XDP redirection. It also emits TCP SYN option signatures from
  verifier-bounds-checked packet loads, avoiding kernel `struct sk_buff` layout
  offsets.
- `netprobe_tc_egress`: TC egress classifier with the same canonical flow-table
  behavior for reverse-direction traffic.
- `netprobe_tc_packet_tap`: tail-call target (slot 1 of `tc_tail_calls`) for
  default-route interfaces carrying `INTERFACE_FLAG_TC_TAP`. Emits bounded
  `PacketTapMeta || packet_bytes` samples (up to 2048 bytes) for L4
  payload-bearing TCP/UDP packets to the unpinned `packet_tap` perf event array,
  gated by a per-flow `flow_table.packets_redirected` claim, and always returns
  `TC_ACT_OK`. The claim is a non-fetching atomic add followed by a re-read
  (fetching atomics need Linux 5.12; the minimum is 5.8), so emitted samples
  never exceed `redirect_budget`, but CPUs racing for the final slot can all
  lose it, and the stored counter can overshoot the budget by the number of
  racing CPUs. Non-initial IPv4 fragments are skipped.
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
- `flow_classification`: unpinned, 65,536 LRU entries keyed like `flow_table`.
  Only userspace writes it (DPI classification), so classification updates
  never overwrite the kernel-owned `flow_table` counters.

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
recorded in `flow_classification` rather than `flow_table.classified_as`. TC
ingress AF_XDP redirect uses a deterministic flow hash modulo the configured XSK
queue count instead of `skb->queue_mapping`, which is egress-only metadata on
many kernels.

`include/vmlinux.h` is generated from Ubuntu 20.04 `5.8.0-23-generic` BTF, the
earliest supported kernel floor for the Phase 3 CO-RE work. See the
"Netprobe eBPF BTF header" section in the repository `BUILD.md` for the
regeneration procedure and source checksum.
