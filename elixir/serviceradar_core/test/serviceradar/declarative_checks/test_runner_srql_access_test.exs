defmodule ServiceRadar.DeclarativeChecks.TestRunnerSrqlAccessTest do
  @moduledoc """
  Whose permissions a check's SRQL reads with: a test run's caller decides it
  through `:srql_authorizer`, and scheduled evaluation reads as the system.
  """
  use ExUnit.Case, async: true

  alias Ash.Error.Forbidden
  alias ServiceRadar.DeclarativeChecks.Evaluation
  alias ServiceRadar.DeclarativeChecks.TestRunner

  @evaluator %{
    user: %{id: "evaluator-1", role: :operator},
    permissions: MapSet.new(["declarative_checks.evaluate"])
  }

  test "a user's run reads through its authorizer, limited to the caller's cameras" do
    camera_scope = {:device_groups, ["00000000-0000-4000-8000-000000000001"]}
    authorizer = fn "in:cameras" -> {:ok, camera_scope} end

    assert {:ok, result} = test_run(srql_authorizer: authorizer)
    assert result["status"] == "healthy"
    assert_received {:srql_executed, "in:cameras", query_opts}
    assert query_opts[:camera_scope] == camera_scope
  end

  test "a user's run executes no SRQL without an authorizer that allows it" do
    refusing = fn _query -> {:error, :forbidden} end

    for opts <- [[], [srql_authorizer: nil], [srql_authorizer: refusing]] do
      assert {:error, %Forbidden{}} = test_run(opts)
      refute_received {:srql_executed, _query, _opts}
    end
  end

  test "a scheduled evaluation of the same check reads as the system" do
    test_pid = self()

    persister = fn _check, rows, _kind, _evaluated_at ->
      send(test_pid, {:evaluated, Enum.map(rows, & &1.status)})
      {:ok, []}
    end

    assert {:ok, _summary} =
             Evaluation.run(check_doc(),
               srql_runner: srql_runner(),
               edge_observations: %{},
               instance_persister: persister,
               emit_events?: false
             )

    assert_received {:evaluated, [:healthy]}
    assert_received {:srql_executed, "in:cameras", query_opts}
    refute Keyword.has_key?(query_opts, :camera_scope)
  end

  defp test_run(opts) do
    TestRunner.run_ephemeral(
      check_doc(),
      %{},
      [scope: @evaluator, skip_srql_nif?: true, srql_runner: srql_runner()] ++ opts
    )
  end

  defp srql_runner do
    test_pid = self()

    fn query, query_opts ->
      send(test_pid, {:srql_executed, query, query_opts})
      {:ok, %{rows: [%{"name" => "camera01.example.com"}]}}
    end
  end

  defp check_doc do
    %{
      "schema_version" => 1,
      "slug" => "srql-access-check",
      "name" => "SRQL Access Check",
      "state" => "draft",
      "target_binding" => %{"mode" => "singleton"},
      "nodes" => [
        %{"id" => "query", "kind" => "srql_query", "config" => %{"query" => "in:cameras"}},
        %{
          "id" => "assert",
          "kind" => "threshold_assert",
          "config" => %{"field" => "row_count", "crit" => %{"op" => "==", "value" => 0}}
        },
        %{"id" => "out", "kind" => "alert_output", "config" => %{}}
      ],
      "edges" => [
        %{"id" => "e1", "source" => "query", "target" => "assert"},
        %{"id" => "e2", "source" => "assert", "target" => "out"}
      ]
    }
  end
end
