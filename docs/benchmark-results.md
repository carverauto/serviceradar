# Retrieve a CI benchmark result

1. Run `bb view <workflow-invocation-id>` from the repository root. Find the
   Bazel invocation ID for the step with `--test_tag_filters=benchmark`.
   A local remote-execution run already prints the Bazel invocation ID.
2. In that invocation, open the benchmark target, for example
   `//go/internal/fastsum:fastsum_bench`. Check whether the test ran or used
   a cached result. Cached numbers describe the original execution.
3. Use the target's test artifacts. For programmatic access, call
   [BuildBuddy GetAction](https://www.buildbuddy.io/docs/enterprise-api/#getaction)
   with the Bazel invocation ID and target label. Find the entry in
   `action[].file[]` with the name below. For a URI ending in
   `/blobs/<digest>/<size>`, run `bb download <digest>/<size> > benchmark.txt`
   from a checkout configured for the same cache. Use a matching extension
   for the JSON file.

| Target | File | Contents |
| --- | --- | --- |
| `go_benchmark` | `test.outputs/benchmark.txt` | Original Go report for benchstat |
| `go_benchmark` | `test.outputs/benchmark.json` | One row per measurement with name, iterations and metrics keyed by unit |
| `rust_benchmark` | `test.outputs/benchmark.txt` | Standalone program output |
| `//elixir/serviceradar_core:bench_driver_test` | `test.outputs/benchmark.txt` | Profile of the generated metric corpus |
| Direct Criterion and other ExUnit targets | `test.log` | Test output, including any printed measurements |

For a fresh sample, run the target with the test cache disabled.

```sh
bazel test --config=remote -c opt --nocache_test_results //go/internal/fastsum:fastsum_bench
```

The default Go run uses one iteration to check that the benchmark executes.
Use repeated runs under comparable conditions before drawing performance
conclusions. CI applies no new timing thresholds.
