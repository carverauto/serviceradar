# Comparison and sizing protocol

## Freeze the comparison

Inventory each Go benchmark by module, package, function, subcase and input
size. Preserve the original reference result and report the pinned version.
Include benchmarks in nested modules. The reviewed main snapshot contains
21 benchmark entry points. Reconcile that count with a fresh discovery
before each comparison. Cover all of these groups.

| Family | Required comparisons |
| --- | --- |
| Paths and configuration | ParsePath, ApplyConfig, ReconcileOutputsUnchanged |
| Processors | Drop Apply, Group ByTags, all three KeepWideEvent cases, ToTag Apply and Apply2, ValueTag BuildApplyRules and BuildApplyRules2, CheckConditionLargeEvent |
| Export | ClickHouseWrite, InfluxDBWrite, JetStreamWrite, MetricName, PrometheusWrite, PrometheusWriteEvent, TCPWrite, UDPWrite |

Use equivalent Rust cases with the same inputs, operations and observable
outputs. Include every discovered benchmark even when the Rust equivalent
is missing. Report that case as blocked. Re-run unchanged upstream cases
separately from instrumented comparisons. The upstream JetStreamWrite test
times a buffered Write in event format. Pair it with equivalent queue
admission. Independently count acknowledged and retained messages. Never
convert queue calls, CPU-only parsing, or scheduled demand into delivery
capacity. Compare equivalent wire formats separately. Report any additional
ServiceRadar work, including native projection, separately.

## Compare at equal guarantees

- Use Linux x86_64 as the primary comparison platform for parity gates,
  and publish ARM64 results separately without pooling them into x86_64
  summaries. Use short BuildBuddy runs only for smoke checks, never as
  parity or capacity evidence.
- Publish a versioned manifest before measurement with workload generator,
  fixed seeds, platform, CPU set, cores, memory, file system, network,
  broker configuration, TLS settings, workers, limits and timeout policy.
  Pin inputs and report default and tuned configurations side by side.
  Give both implementations the same tuning budget and hardware.
- Define the primary unit and direction for every case in advance. Use
  elapsed time per validated operation for microbenchmarks and maximum
  sustainable confirmed points per second under the same latency, memory
  and recovery limits for end-to-end runs. Register separate latency,
  CPU per point, allocation and memory cases where measured. When zero is
  the physical minimum, require zero and describe a tie honestly.
- Interleave at least ten independent paired trials in randomized order
  after warmup. Publish individual trials, medians and paired confidence
  intervals with a stated multiple-comparison correction. Define speedup
  as baseline time divided by Rust time or Rust rate divided by baseline
  rate. The 1.20 decisive margin (a lower simultaneous 95% confidence bound
  of at least 1.20 for every speedup) is a proposal subject to approval.
  Predeclare absolute floors, such as zero allocations, separately from
  speedups. No weighted average, fastest sample, omitted regression or
  unmeasured case can pass the suite.
- Require equal semantics, including exact decoded values and target
  identity, ordering where promised, complete accounting, backpressure,
  failover behavior, stream retention and replica policy. Missing,
  corrupted, duplicate or misattributed results invalidate a win.
  A broken reference needs a corrected comparison and a published
  explanation. Timeouts and overload remain visible.

## Find sustainable deployment limits

1. Reuse one independent Rust device simulator and deterministic schedules.
   Compare verified TLS, real HTTP/2 and identical gNMI profiles, with
   single and multi-update frames, snapshot and resync, staggered and
   synchronized samples, mixed intervals and ON_CHANGE bursts. Include
   interface names containing slashes and counters above 2^53.
2. Sweep devices, ports, leaves, intervals, notifications, payload sizes,
   batches and outstanding PubAcks. At a fixed input, isolate generation,
   processing, publication and broker-only controls. Vary workers per
   collector, independent collector processes per cluster, file replicas
   and network delay. Repeat with leaf disconnect, backlog replay, slow
   consumers, storage limits, broker restart, one failed replica and a
   deterministic commit-to-ack interruption (failing after successful
   writer commit and before acknowledgement, proving redelivery and
   verifying independent store readback of exactly one row per expected
   source identity in StarRocks and CNPG tested independently). Include
   the empty-hub-history restart sequence: expire or clear copied messages
   from the hub stream so hub source history is empty, disconnect the leaf
   while local publication continues, restart the hub, reconnect the leaf,
   trigger the post-commit pre-ack interruption and redelivery, and verify
   independent readback of exactly one row per expected sample and source
   identity in each active store mode tested independently.
3. Measure timestamped stages through writer commit, fresh SRQL rows,
   concurrent interface charts and catch-up against StarRocks and CNPG separately.
   Report bytes per row, retention, queries and rollup costs. Verify
   series and source identity against independent expected rows.
4. Measure offered, acknowledged, committed and queryable rates separately,
   p50/p95/p99/p99.9 age from scheduled release, worst device, missed
   intervals, CPU, RSS, allocations, disk, queue depth and lag slope.
   Include warmup, steady state of at least one hour, a soak of at least
   24 hours at the proposed working load, and a bounded recovery deadline.
   Hold the load below the first growing backlog, loss or latency breach.
   Repeat near the boundary with a failed component and publish headroom.
5. Publish a calculator and reproducible synthetic reports. Sampled demand
   is devices times interfaces times leaves divided by interval in seconds.
   Add measured change and snapshot rates. Round up batches separately
   per device and flush window, respecting byte limits. Give separate
   recommendations for devices per collector and collectors per broker
   cluster. Do not extrapolate from a single short run, a BuildBuddy smoke
   check or an unreplicated host.
