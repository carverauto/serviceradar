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
| `go_benchmark` | `test.outputs/benchmark.json` | Array of results with `name`, `iterations`, and `metrics` keyed by unit |
| `rust_benchmark` | `test.outputs/benchmark.txt` | Standalone program output |
| `//elixir/serviceradar_core:bench_driver_test` | `test.outputs/benchmark.txt` | Profile of the generated metric corpus |
| Direct Criterion and other ExUnit targets | `test.log` | Test output, including any printed measurements |

Each Go result line contributes one object. The `metrics` map includes only
finite numeric values. Use the text report for the complete output.

The Elixir driver ignores operator profile settings. Its `observed_*` rates
and projections use synthetic model inputs. When running
`metric_fixture_profile.exs` standalone, you can select the corpus with
`METRIC_FIXTURE_PROFILE_DIR` and override the model with
`OBSERVED_METRIC_MESSAGES_PER_SECOND`, `CURRENT_AGENT_COUNT`,
`TARGET_AGENT_COUNT`, and `DURABLE_CONSUMER_COUNT`.

With minimal remote downloads, a cached invocation can list only `test.log`.
For the exact sample, use the original execution's invocation ID. To expose
the reports on a cache hit, use the same revision and build settings as
the original run. This example matches the CI lane's integration flag and
enables top-level downloads. Check for `(cached)` in the result. A cache
miss produces a new sample.

```sh
bazel test --config=remote -c opt --//build:enable_integration_tests \
  --remote_download_toplevel //go/internal/fastsum:fastsum_bench
```

For a fresh sample, run the target with the test cache disabled.

```sh
bazel test --config=remote -c opt --nocache_test_results //go/internal/fastsum:fastsum_bench
```

The default Go run uses one iteration to check that the benchmark executes.
Use repeated runs under comparable conditions before drawing performance
conclusions. CI applies no new timing thresholds.
