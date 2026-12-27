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
pulls, file-backed NATS 2.14.0 broker, graceful restart, and every reconstruction assertion.
It adds address presence, lazy timing-wheel expiry, per-agent snapshot tracking, and a
representative remote endpoint on every `connected` endpoint lease (one of 4,096 synthetic
upstream services, varying per port-reuse generation), which the reconstruction checks
compare on both the current and the prior owner. Unchanged renewal rounds and the stale
renewal control are sent as `RENEW`; only new leases are `OPEN`. The replay timer and memory
figures include the initial `advance_time(0)` wheel drain that makes the shard query-ready.
It reports both the shard's accounted allocated bytes (exact for slabs and vectors, a
bucket-level estimate for std hash maps; printed as `bytes_per_key_exact`) and Linux
`/proc/self/statm` OS RSS delta.

| Keys / profile | Events | `SRO1` payload | Replay | Decode+apply | Wait | Accounted alloc / key | RSS delta / key | Lookup rate | Evidence |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 100k / single | 500,006 | 39.0 MB | 0.21 s | 0.13 s | 0.04 s | 134.1 B | 121.9 B | 4.78M/s | [100k single](https://carverauto.buildbuddy.io/invocation/9f1ea683-a1f1-4dc2-b286-be927d67eb98) |
| 100k / mixed | 606,006 | 52.0 MB | 0.29 s | 0.17 s | 0.07 s | 151.8 B | 143.3 B | 4.81M/s | [100k mixed](https://carverauto.buildbuddy.io/invocation/ebcd72f4-2ac7-4137-99b9-771dd85359b5) |
| 100k / reuse | 930,006 | 84.5 MB | 0.61 s | 0.40 s | 0.13 s | 202.5 B | 192.3 B | 2.96M/s | [100k reuse](https://carverauto.buildbuddy.io/invocation/9f3be774-dd2c-4033-8c46-a4b5c27ed233) |
| 2.5M / single | 12,500,006 | 975 MB | 8.95 s | 6.78 s | 1.49 s | 120.9 B | 118.4 B | 1.62M/s | [2.5M single](https://carverauto.buildbuddy.io/invocation/2cbc1db9-5810-4b78-9600-0a7364c089ad) |
| 2.5M / mixed | 15,150,006 | 1.30 GB | 9.59 s | 7.01 s | 2.21 s | 141.3 B | 138.8 B | 1.75M/s | [2.5M mixed](https://carverauto.buildbuddy.io/invocation/dce9e7bd-4f25-42f8-8a19-568e7a6aabc7) |
| 2.5M / reuse | 23,250,006 | 2.12 GB | 15.77 s | 11.48 s | 3.62 s | 189.6 B | 188.8 B | 1.60M/s | [2.5M reuse](https://carverauto.buildbuddy.io/invocation/aa826781-f081-44ed-a81d-070128373958) |

The 200 B/key gate applies at 2.5M keys. The 100k `reuse` run exceeds it because the fixed
16,384-entry chunk headroom of each slab is spread over 25x fewer keys.

Seeding (outside the replay timer) took `7.16 s`, `8.30 s`, and `13.34 s` at 2.5M keys
(`single`, `mixed`, `reuse`). Raw test output prints the seed line with the label
`ownership_nif_seed` from before the pure-Rust crate pivot.

2.5M-key accounted memory breakdown (bytes). Key entries include a 16-byte per-key block
(history head, wheel deadline and doubly-linked wheel links), so the wheel itself is only its
16,384-slot head array:

| Profile | Key entries | Key slots | Intervals (28 B) | Owners + slots + agents | Addr presence + slots | Wheel | Agent keys | Remote table | Total alloc | RSS delta |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| single | 110.6 MB | 19.9 MB | 70.2 MB | 14.4 MB | 76.9 MB | 0.07 MB | 10.1 MB | 0.1 MB | 302.3 MB | 295.9 MB |
| mixed | 110.6 MB | 19.9 MB | 111.0 MB | 14.4 MB | 76.9 MB | 0.07 MB | 20.1 MB | 0.1 MB | 353.2 MB | 347.1 MB |
| reuse | 110.6 MB | 19.9 MB | 231.2 MB | 14.4 MB | 76.9 MB | 0.07 MB | 20.7 MB | 0.1 MB | 474.0 MB | 472.0 MB |

The synthetic corpus assigns 2.5M unique IPv6 addresses (one per key), inflating address
presence to 30.8 B/key. In realistic deployments where 128-2,000 keys share a host IP, that
component drops below 0.5 B/key (leaving ~91 B, ~111 B, and ~159 B per key).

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
owner on 2026-12-26 for the standalone diagnostic collector, with pragmatic live lab checks
authorized for `0.1` and `0.4`. The waiver covers `0.10` only: `0.1` and `0.4` remain open,
and P1 remains the build gate before P2-P8.
