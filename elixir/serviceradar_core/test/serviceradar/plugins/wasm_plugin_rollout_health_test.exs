defmodule ServiceRadar.Plugins.WasmPluginRolloutHealthTest do
  @moduledoc """
  What a plugin's results say about an update: verified, failed, or no worse
  than the package it replaces. The results are built by hand in the shape
  `WasmPluginRolloutArtifact.load_evidence/3` returns.
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.WasmPluginRolloutArtifact, as: Artifact

  @applied_at ~U[2026-01-15 12:00:00Z]
  @previous %PluginPackage{id: "00000000-0000-4000-8000-000000000001", content_hash: "aa"}
  @candidate %PluginPackage{id: "00000000-0000-4000-8000-000000000002", content_hash: "bb"}

  test "a problem the previous package already had passes without counting as verified" do
    for problem <- [[outcome: :unknown], [ingest_failed?: true]] do
      evidence = evidence([result(@candidate, problem)], [result(@previous, problem)])

      assert judge(evidence) == {:ready, "unhealthy_before_update"}
    end
  end

  test "a problem the previous package did not have fails the candidate" do
    healthy = result(@previous)
    unknown = result(@previous, outcome: :unknown)

    for {label, before, candidate_problem} <- [
          {"healthy before", [healthy], [outcome: :unknown]},
          {"recovered before the update", [healthy, unknown], [outcome: :unknown]},
          {"no result before", [], [outcome: :unknown]},
          {"another problem before", [unknown], [ingest_failed?: true]},
          {"one more problem than before", [unknown], [outcome: :unknown, ingest_failed?: true]}
        ] do
      evidence = evidence([result(@candidate, candidate_problem)], before)

      assert judge(evidence) == {:failed, "candidate_reported_unhealthy"}, label
    end
  end

  test "only the previous package's own results excuse the candidate" do
    for {label, before} <- [
          {"stamped for another package", result(@candidate, outcome: :unknown)},
          {"another module's hash", result(@previous, outcome: :unknown, content_hash: "cc")},
          {"no hash", result(@previous, outcome: :unknown, content_hash: nil)}
        ] do
      evidence = evidence([result(@candidate, outcome: :unknown)], [before])

      assert judge(evidence) == {:failed, "candidate_reported_unhealthy"}, label
    end
  end

  test "a problem waits while the previous package's newest result is not settled" do
    candidate = [result(@candidate, outcome: :unknown)]
    older_healthy = result(@previous, received_at: DateTime.shift(@applied_at, minute: -10))
    unsettled = result(@previous, outcome: :unknown, settled?: false)

    assert judge(evidence(candidate, [unsettled, older_healthy])) == :waiting

    settled = %{unsettled | settled?: true}

    assert judge(evidence(candidate, [settled, older_healthy])) ==
             {:ready, "unhealthy_before_update"}
  end

  test "a candidate result without problems needs no settled previous result" do
    unsettled = result(@previous, outcome: :unknown, settled?: false)

    assert judge(evidence([result(@candidate)], [unsettled])) ==
             {:ready, "candidate_health_verified"}
  end

  test "another module's hash fails even when the previous package was failing" do
    before = [result(@previous, outcome: :unknown)]
    wrong_module = result(@candidate, outcome: :unknown, content_hash: "cc")

    assert judge(evidence([wrong_module], before)) == {:failed, "candidate_reported_unhealthy"}
  end

  test "a known problem waits until the result can no longer gain another one" do
    before = [result(@previous, outcome: :unknown)]
    unsettled = result(@candidate, outcome: :unknown, settled?: false)

    assert judge(evidence([unsettled], before)) == :waiting
  end

  test "a candidate that works where the previous package failed is verified" do
    before = [result(@previous, outcome: :unknown)]
    results = [result(@candidate), result(@candidate, outcome: :unknown)]

    assert judge(evidence(results, before)) == {:ready, "candidate_health_verified"}
  end

  test "evidence that could not be read decides nothing" do
    assert judge(%{unavailable: true}) == :waiting
  end

  test "an unhealthy candidate stays blocked only by a rollout that compared it" do
    unhealthy = "candidate_reported_unhealthy"
    compared = Artifact.normalize_policy(%{})

    refute Artifact.failure_blocks_candidate?(rollout(unhealthy, %{"soak_seconds" => 300}))
    assert Artifact.failure_blocks_candidate?(rollout(unhealthy, compared))
    assert Artifact.failure_blocks_candidate?(rollout("candidate_health_timeout", %{}))
  end

  defp judge(evidence) do
    failure = Artifact.candidate_failure(evidence, @candidate, @applied_at)
    ready? = Artifact.candidate_ready?(evidence, @candidate, @applied_at)

    case {failure, ready?} do
      {{reason, _detail}, false} -> {:failed, reason}
      {nil, true} -> {:ready, Artifact.ready_reason(evidence, @candidate, @applied_at)}
      {nil, false} -> :waiting
    end
  end

  # Both result lists are newest first.
  defp evidence(results, before) do
    %{
      stable_version: "1.0.0",
      on_no_evidence: "pass_after_soak",
      results: results,
      baseline: %{package: @previous, results: before}
    }
  end

  defp result(package, attrs \\ []) do
    Map.merge(
      %{
        received_at: DateTime.shift(@applied_at, minute: 1),
        observed_at: DateTime.shift(@applied_at, minute: 1),
        package_id: package.id,
        content_hash: package.content_hash,
        outcome: :ran,
        ingest_failed?: false,
        settled?: true
      },
      Map.new(attrs)
    )
  end

  defp rollout(blocked_reason, policy),
    do: %AddonRollout{blocked_reason: blocked_reason, policy: policy}
end
