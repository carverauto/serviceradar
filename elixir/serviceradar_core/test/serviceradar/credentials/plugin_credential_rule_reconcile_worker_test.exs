defmodule ServiceRadar.Credentials.PluginCredentialRuleReconcileWorkerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Credentials.PluginCredentialRuleReconcileWorker

  defmodule FakeMaterializer do
    @moduledoc false

    def reconcile_all_for_agent("agent-fail", opts) do
      send(opts[:test_pid], {:reconcile_all, "agent-fail", opts[:connected_agents]})
      {:error, :boom}
    end

    def reconcile_all_for_agent(agent_uid, opts) do
      send(opts[:test_pid], {:reconcile_all, agent_uid, opts[:connected_agents]})

      {:ok,
       %{
         rules: 2,
         resolved_inputs: 2,
         desired_assignments: 4,
         upserted: 2,
         unchanged: 2,
         disabled: 0
       }}
    end
  end

  test "reconcile_agents aggregates materializer results per agent" do
    agents = [
      %{uid: "agent-a"},
      %{"uid" => "agent-b"},
      %{uid: ""},
      %{uid: "agent-fail"}
    ]

    {summary, log} =
      with_log([level: :warning], fn ->
        PluginCredentialRuleReconcileWorker.reconcile_agents(agents,
          materializer: FakeMaterializer,
          test_pid: self()
        )
      end)

    # The console prints only the message, so the failed agent and its reason must be in it.
    assert log =~ "agent_uid=agent-fail"
    assert log =~ "reason=:boom"

    assert_receive {:reconcile_all, "agent-a", ^agents}
    assert_receive {:reconcile_all, "agent-b", ^agents}
    assert_receive {:reconcile_all, "agent-fail", ^agents}

    assert summary == %{
             agents: 2,
             failed_agents: 1,
             skipped_agents: 1,
             rules: 4,
             resolved_inputs: 4,
             desired_assignments: 8,
             upserted: 4,
             unchanged: 4,
             disabled: 0,
             skips: %{}
           }
  end
end
