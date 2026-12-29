defmodule ServiceRadar.Bench.BenchDriverTest do
  @moduledoc """
  Runs the Elixir benches so they cannot rot (#3855).

  These are plain scripts that self-execute on load: nothing ran them, so like the Go benchmarks
  they compiled review and then went stale. This drives them the way the Go runner drives a test
  binary's benchmarks -- it asserts they still EXECUTE, and asserts nothing about their numbers.

  ## Which benches run here, and which cannot

    * `metric_fixture_profile` -- needs a MetricBatch corpus, generated here rather than
      committed. Runs.
    * `metric_fixture_cnpg_insert` -- NOT here. It uses `Repo` and `BulkInsert`, so it needs a
      live database and belongs in the integration tier behind the CNPG fixture lifecycle, not
      in a unit-speed benchmark sweep. Fixtures alone do not make it runnable, which is why the
      generator above does not close it.

  ## Sized down, deliberately

  The bench takes its workload from the environment, and this driver keeps it small: the point
  is that it still runs, not that a number is stable enough to compare.
  """
  # NOT tagged :benchmark at the ExUnit level. The Bazel target carries that tag for CI
  # selection; repeating it here would mean a helper that excludes :benchmark -- which
  # test/test_helper.exs does in every branch -- silently skips these and reports green.
  use ExUnit.Case, async: false

  @synthetic_model_env [
    {"OBSERVED_METRIC_MESSAGES_PER_SECOND", "1.0"},
    {"CURRENT_AGENT_COUNT", "10"},
    {"TARGET_AGENT_COUNT", "100"},
    {"DURABLE_CONSUMER_COUNT", "2"}
  ]

  @profile_env_vars ["METRIC_FIXTURE_PROFILE_DIR" | Enum.map(@synthetic_model_env, &elem(&1, 0))]

  setup do
    # The bench reads its configuration from the environment and self-executes on require, so
    # the variable is set before the load and cleared afterwards -- a leaked value would
    # silently change the next run's workload.
    previous = Map.new(@profile_env_vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    :ok
  end

  test "the metric fixture profile bench still runs, over a generated corpus" do
    Code.require_file(Path.join(__DIR__, "metric_fixture_generator.exs"))

    unique = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "serviceradar-bench-metric-fixtures-#{unique}")
    on_exit(fn -> File.rm_rf(dir) end)

    paths = ServiceRadar.Bench.MetricFixtureGenerator.write!(dir)

    # NOT VACUOUS. If the generator wrote nothing, the bench would read an empty directory,
    # report zeroes, and pass -- measuring nothing while looking healthy.
    assert length(paths) > 0, "the generator produced no fixtures"

    System.put_env([{"METRIC_FIXTURE_PROFILE_DIR", dir} | @synthetic_model_env])

    output = capture_bench("metric_fixture_profile.exs")

    # Asserts the bench CONSUMED the corpus, not merely that it printed a report. Matching
    # `fixture_dir=` alone would pass on a bench pointed at an EMPTY directory: it would report
    # zeroes and exit 0, measuring nothing while looking healthy. Tying the count back to what
    # the generator wrote is what makes the two halves agree.
    assert output =~ "files=#{length(paths)}",
           "the bench did not report reading #{length(paths)} fixtures, so it did not process " <>
             "the generated corpus:\n#{output}"

    # A corpus that decoded to no points would produce per-point averages of zero and still
    # print a well-formed report.
    assert decoded_points(output) > 0,
           "the bench decoded zero metric points, so the fixtures carried no payload:\n#{output}"

    # CaptureIO keeps this report out of test.log. Publish the validated
    # synthetic run alongside the Go and Rust benchmark artifacts.
    report = String.replace(output, "fixture_dir=#{dir}", "fixture_dir=generated")

    assert report =~ "fixture_dir=generated"
    refute report =~ dir
    assert report =~ "assumed_current_agents=10"
    assert report =~ "observed_messages_per_second=1.000"
    assert report =~ "durable_consumers=2"
    assert report =~ "100-agent linear projection"

    publish_report(System.get_env("TEST_UNDECLARED_OUTPUTS_DIR"), report)
  end

  defp publish_report(path, _report) when path in [nil, ""], do: :ok

  defp publish_report(path, report) do
    case File.write(Path.join(path, "benchmark.txt"), report) do
      :ok -> :ok
      {:error, reason} -> IO.warn("Could not publish benchmark report: #{inspect(reason)}")
    end
  end

  # Returns 0 when the line is absent, so a bench that never printed it fails the assertion
  # rather than crashing on a nil match.
  defp decoded_points(output) do
    case Regex.run(~r/^metric_points=(\d+)$/m, output) do
      [_, count] -> String.to_integer(count)
      nil -> 0
    end
  end

  # The scripts end in a bare call, so requiring the file runs the bench. Compiled fresh each
  # time because Code.require_file/1 is a no-op for a path already loaded, and a second bench in
  # the same VM would then silently not run.
  defp capture_bench(script) do
    path = Path.join(__DIR__, script)
    Code.unrequire_files([path])

    ExUnit.CaptureIO.capture_io(fn -> Code.require_file(path) end)
  end
end
