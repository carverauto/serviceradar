# Synthetic ownership replay costs

This investigation follows the failed preliminary replay gates in
[PR #5958](https://github.com/carverauto/serviceradar/pull/5958). It
separates allocation costs from replay phases before selecting further work.
This document records both the initial JSON/ETS cost investigation and the subsequent
pure-Rust `rust/ownership-index` + `SRO1` binary-wire follow-up (2026-12-27), which
passed both Phase 0 gates (tasks 0.2 and 0.3).

## Fixed experiment and comparison rules

Protocol 2 keeps the original corpus, owner context, history distributions,
500-event JSON messages, eight-message pulls, file-backed NATS 2.14 broker and
four BEAM schedulers. Every numbered message, event count, final acknowledgement,
current and historical owner, duplicate/stale closure and expiry boundary still
has to pass. Capacity verdicts remain separate from ExUnit correctness.

The new counters split replay wall time into pull submission, message wait, JSON
decode, event application, acknowledgement submission and the remaining work.
Application includes base64 decoding, owner serialization/interning, interval
updates and event accounting. These are elapsed spans in the consumer process,
not CPU samples; scheduling and GC can affect every phase. Other work includes
setup, final acknowledgement settlement and instrumentation between spans.

Memory reports each ETS table, VM binary growth before and after verification,
known off-heap payload, and logical/referenced key/history byte sums. The existing
verdict still uses ETS memory plus the larger of post-verification VM binary
growth and known off-heap payload. Snapshots follow GC of the test process only.
Referenced-byte sums are diagnostics, not allocation totals: shared backing can
be counted repeatedly, and these sums do not include allocator/object overhead.
[The Erlang binary API](https://www.erlang.org/docs/28/apps/stdlib/binary.html#referenced_byte_size/1)
defines the underlying-binary measurement.

`OWNERSHIP_REPLAY_COPY` selects `none` (default), `key`, or `history`. The latter
two call `:binary.copy/1` on the decoded key or updated history before ETS insert.
Both preserve bytes. They are benchmark experiments, not production choices.
The key path otherwise retains the result of
[Elixir 1.19.4 base64 decoding](https://github.com/elixir-lang/elixir/blob/v1.19.4/lib/elixir/lib/base.ex#L821-L884).
The instrumentation and copy-mode dispatch change the measurement protocol;
protocol 2 timings must not be presented as a speedup over uninstrumented #5958.

Run one attempt per setting, sequentially on shared RBE, without a dedicated CPU
reservation. First compare 100,000 single-history keys. Promote an allocation
candidate only when unchanged reconstruction passes and memory components explain
its direction. Confirm at 2.5M keys, then probe the untouched mixed/reuse profiles.
Report slower and null attempts; do not choose favorable reruns. Timeout is 1,800
seconds with one attempt. Seed/publish, broker restart and final verification are
outside replay timing. No live data or deployment is involved.

## Hypotheses and parameter effects

| Hypothesis / factor | Discriminating result | Outcome |
| --- | --- | --- |
| Stored decoded-key representation contributes to the memory gap | Key-only copy reduces ETS/binary memory with identical bytes and reconstruction | About 107 bytes/key lower at 100k and 105 bytes/key lower at 2.5M; confirmed for the single-history corpus |
| Incremental histories account for the gap | History-only copy reduces the corresponding memory components | ETS and referenced bytes unchanged at 100k; small VM variation is inconclusive, so no combined-copy trial |
| Consumer pull/wait dominates elapsed replay | Pull/wait exceeds decode/application elapsed spans | Decode takes about 62-69% at 100k and 60-68% at scale; pull/wait spans are smaller, without attributing background transport CPU |
| Final verification accounts for the memory gap | Binary growth falls materially between the two snapshots | Less than 0.4 MB difference at 100k, insufficient to explain the roughly 11 MB key-copy delta |

The key-copy observation identifies an allocation effect in this pinned toolchain.
Logical and referenced byte totals are equal with and without copying: it is not
evidence of an oversized parent payload being retained. Exact VM representation
and allocator attribution remain unmeasured. History-only copying is retained as
a reproducible negative comparison, not an optimization recommendation.

## Attempt ledger

All attempts below use source SHA-256
`7dcbd26ec70c5b7a2af5678b17cffa162582acfd1f797cfee311f4b30a536001`.
They use the Bazel dependencies at base commit `88c5a32479`: OTP 28.1, Elixir
1.19.4, Gnat 1.18.0, Jason 1.4.5 and NATS 2.14.0 on Linux amd64.
Counts and payload bytes match across settings for the same profile and key count.
Every completed attempt passed reconstruction. Figures here are rounded;
the linked BuildBuddy output contains the synthetic raw measurements.

| Keys / profile | Copy | Replay | Memory floor/key | Key ETS | VM binary growth after verification | Evidence |
| --- | --- | --- | --- | --- | --- | --- |
| 100k / single | none | 6.5 s | 278 B | 17.6 MB | 9.9 MB | [baseline](https://carverauto.buildbuddy.io/invocation/f6f6e8d0-2976-4e89-82f4-25af8ad66eb9) |
| 100k / single | history | 6.8 s | 271 B | 17.6 MB | 9.2 MB | [history copy](https://carverauto.buildbuddy.io/invocation/f5d148b3-dea0-4a2e-9c32-4bf0efea1b0f) |
| 100k / single | key | 8.2 s | 170 B | 15.6 MB | 1.2 MB | [key copy](https://carverauto.buildbuddy.io/invocation/76975385-67eb-497b-89c7-0488a7ef0e43) |
| 2.5M / single | none | 162 s | 270 B | 440 MB | 229 MB | [scale baseline](https://carverauto.buildbuddy.io/invocation/433ade79-a04b-460f-b089-0304cdf967da) |
| 2.5M / single | key | 152 s | 164 B | 391 MB | 14 MB | [scale key copy](https://carverauto.buildbuddy.io/invocation/eed8789e-3ff8-42a7-8c90-98f1cc9c30a0) |
| 2.5M / mixed | key | 239 s | 194 B | 395 MB | 86 MB | [mixed scale](https://carverauto.buildbuddy.io/invocation/51436ecc-dedc-41c5-a78d-1f8888d1638e) |
| 2.5M / reuse | key | 432 s | 270 B | 403 MB | 267 MB | [heavy-reuse scale](https://carverauto.buildbuddy.io/invocation/67d44f61-04bc-4ef7-b3f3-b394e85ba5ee) |

Each 100k corpus contains 500,006 events in 1,001 messages and about 363 MB of
JSON. Owner tables are unchanged at about 0.11 MB each. Key-copy reduced key ETS
by about 2 MB and VM binary growth by about 9 MB. Its elapsed time increased;
this experiment has not established a replay speed improvement.

The instrumented 2.5M-key baseline passed reconstruction but exceeded replay by
about 42 seconds and memory by about 70 bytes/key. JSON decode took about 110 s
(68%), application 38 s (23%), message wait 11 s (7%), and all remaining spans
about 2 s. Both owner tables were about 2.5 MB each; verification changed binary
growth by less than 0.1 MB. Seeding about 9 GB took 277 s outside the replay timer.

At 2.5M keys, copying keys reduced key ETS by 49 MB and binary growth by 214 MB,
about 264 MB combined. Key/history bytes and owner table sizes stayed equal.
The memory floor was below 200 bytes/key, but replay still exceeded 120 s by
about 32 s. Decode took about 95 s (62%), application 34 s (23%) and wait 21 s
(14%). This single shared-RBE attempt is not a causal speedup claim: the small
key-copy attempt was slower, and seeding also varied substantially across runs.

The mixed profile also passed reconstruction, with only about 6 bytes/key below
the memory target before missing shard costs. Replay exceeded the target by
about 119 s: decode took 160 s (67%), application 63 s (26%) and wait 14 s (6%).
Its 15.2M events occupied about 11 GB of JSON; seeding took 333 s outside replay.

Heavy reuse passed reconstruction but exceeded memory by about 70 bytes/key and
replay by 312 s. Decode took about 258 s (60%), application 149 s (35%) and wait
18 s (4%). Its 23.3M events occupied about 17 GB of JSON, seeded in 490 s outside
replay. The history bytes alone grew to 264 MB. All three key-copy scale runs
still exceeded the replay target; two passing memory floors do not close the
complete-shard gate.

The seven attempts used about 40 minutes of remote ExUnit execution, including
generation, seeding, restart and verification, and about 48 GB of synthetic JSON
published across disposable brokers. No failed or retried experiment is omitted.
Formatting, repository validation and CI are separate from this research cost.

## Reproduction and remaining work

Use the existing target with a selected profile, key count and copy mode:

```sh
bazel test -c opt --config=remote \
  //elixir/serviceradar_core:ownership_replay_spike_single_test \
  --test_env=OWNERSHIP_REPLAY_KEYS=100000 \
  --test_env=OWNERSHIP_REPLAY_COPY=none \
  --test_output=all --test_timeout=1800 --flaky_test_attempts=1 \
  --nocache_test_results
```

Replace `single` with `mixed` or `reuse`, the key count with `2500000`, and copy
with `key` or `history` as needed. Default 2,500-key runs check correctness only.
Run comparison settings sequentially; a three-target invocation adds contention.

Ordinary CI also runs `ownership_replay_spike_mixed_copy_key_test` and
`ownership_replay_spike_mixed_copy_history_test` at the small default size. Their
fixed copy modes preserve coverage of the opt-in branches, with depths 1, 4 and 32
and the same close/expiry controls. No separate test file or production seam is
needed.

The allocation question is resolved for this bounded experiment: key-copy is the
best measured memory setting, and history-copy showed no structural improvement
in the single-history comparison. The next useful timing experiment should keep
the corpus and reconstruction checks fixed and compare an agreed event encoding
against the JSON baseline. Decode dominates every measured profile; this is a
reason to measure that boundary, not a production encoding decision.

No result here includes the missing expiry, snapshot, address-presence, placement,
enrichment, notification, budget, concurrency or replay-to-live shard behavior.
No production storage or wire decision is selected, and the original gates remain.


## Pure-Rust shard store and SRO1 binary wire follow-up (2026-12-27)

Because JSON decode took 60-68% of replay wall time and ETS tuple/binary overheads pushed
heavy reuse past 200 bytes/key, the follow-up replaced both with:

- Standalone pure-Rust crate `rust/ownership-index` (`serviceradar-ownership-index`, zero
  external dependencies, zero BEAM/NIF coupling) intended to be embedded directly inside
  `serviceradar-telemetry-writer` (#7829, PR #7837).
- Compact `SRO1` binary batch framing with a batch-local owner dictionary (replacing repeated
  JSON owner objects and base64-encoded keys).

The benchmark keeps the exact synthetic `2001:db8::/32` corpus, owner context (256-byte
cmdline and `ExecutableOwnership`), history depth profiles, 500-event batching, 8-message
pulls, file-backed NATS 2.14.0 broker, graceful restart, and every reconstruction assertion
(plus address presence, lazy timing-wheel expiry, and per-agent snapshot tracking). It also
reports both exact container allocated bytes and Linux `/proc/self/statm` OS RSS delta.

| Keys / profile | Events | `SRO1` payload | Replay | Decode+apply | Wait | Exact alloc / key | RSS delta / key | Lookup rate | Evidence |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 100k / single | 500,006 | 31.8 MB | 0.48 s | 0.23 s | 0.20 s | 123.6 B | 111.7 B | 2.04M/s | [100k single](https://carverauto.buildbuddy.io/invocation/ee12eea6-8b37-464b-b368-9f9fbaab5353) |
| 100k / mixed | 606,006 | 44.2 MB | 0.53 s | 0.29 s | 0.20 s | 139.4 B | 130.2 B | 2.21M/s | [100k mixed](https://carverauto.buildbuddy.io/invocation/37664fce-4034-4825-bcca-4ac9778fdd33) |
| 100k / reuse | 930,006 | 74.3 MB | 0.70 s | 0.43 s | 0.24 s | 182.9 B | 172.6 B | 1.67M/s | [100k reuse](https://carverauto.buildbuddy.io/invocation/122cc628-45a3-4df5-86cf-73d927ef94bb) |
| 2.5M / single | 12,500,006 | 795 MB | 13.68 s | 8.99 s | 4.09 s | 112.8 B | 110.3 B | 1.71M/s | [2.5M single](https://carverauto.buildbuddy.io/invocation/619df1a9-7750-4245-a74e-a4578767f1fc) |
| 2.5M / mixed | 15,150,006 | 1.11 GB | 19.81 s | 12.11 s | 6.72 s | 130.8 B | 128.4 B | 1.24M/s | [2.5M mixed](https://carverauto.buildbuddy.io/invocation/af397dbc-23bb-4fae-96c0-af2a24936673) |
| 2.5M / reuse | 23,250,006 | 1.86 GB | 26.98 s | 17.20 s | 8.57 s | 172.2 B | 171.5 B | 1.30M/s | [2.5M reuse](https://carverauto.buildbuddy.io/invocation/712d3f6a-87c4-4eb3-a6f0-87d9cdd23f86) |

Seeding (outside the replay timer) took `20.05 s`, `31.10 s`, and `38.06 s` at 2.5M keys
(`single`, `mixed`, `reuse`). Raw test output prints the seed line with the label
`ownership_nif_seed` from before the pure-Rust crate pivot.

2.5M-key exact memory breakdown (bytes):

| Profile | Key entries | Key slots | Intervals (24 B) | Owners + slots + agents | Addr presence + slots | Wheel | Agent keys | Total alloc | RSS delta |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| single | 80.3 MB | 19.9 MB | 60.2 MB | 14.4 MB | 76.9 MB | 20.1 MB | 10.1 MB | 281.9 MB | 275.8 MB |
| mixed | 80.3 MB | 19.9 MB | 95.2 MB | 14.4 MB | 76.9 MB | 20.1 MB | 20.1 MB | 326.9 MB | 320.9 MB |
| reuse | 80.3 MB | 19.9 MB | 198.2 MB | 14.4 MB | 76.9 MB | 20.1 MB | 20.7 MB | 430.6 MB | 428.8 MB |

The synthetic corpus assigns 2.5M unique IPv6 addresses (one per key), inflating address
presence to 30.8 B/key. In realistic deployments where 128-2,000 keys share a host IP, that
component drops below 0.5 B/key (leaving ~82 B, ~100 B, and ~141 B per key).

Reproduce on remote Bazel:

```sh
bazel test -c opt --config=remote //rust/ownership-index:ownership_index_replay_bench \
  --test_env=OWNERSHIP_REPLAY_KEYS=2500000 \
  --test_env=OWNERSHIP_REPLAY_PROFILE=reuse \
  --test_output=all --test_timeout=1800 --flaky_test_attempts=1 --nocache_test_results
```

Replace `reuse` with `single` or `mixed`, or `2500000` with `100000`. Default CI unit and
integration checks run `//rust/ownership-index:ownership_index_test` and
`//rust/ownership-index:replay_integration_test` (2,500 keys, `mixed`).

Decision 13's formal zero-loss kernel closure proof (`task 0.10`) was waived by the product
owner on 2026-12-26 for the standalone diagnostic collector. With `0.2` and `0.3` passing,
Phases 1-8 are unblocked while pragmatic lab checks `0.1` and `0.4` remain tracked.
