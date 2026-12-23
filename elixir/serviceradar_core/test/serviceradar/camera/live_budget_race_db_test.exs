defmodule ServiceRadar.Camera.LiveBudgetRaceDbTest do
  @moduledoc false
  # Unboxed: two claims only race on independent database connections.

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Camera.LiveBudget
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures

  @moduletag :integration
  @moduletag sandbox: :unboxed

  test "claims that race for the last slot admit exactly one" do
    viewer = %{id: Ecto.UUID.generate()}
    {:ok, %{limit: limit}} = LiveBudget.status(viewer)

    for _ <- 1..(limit - 1)//1, do: assert(:ok = LiveBudget.hold(viewer, session!().id, "tab"))

    parent = self()

    tasks =
      for session <- [session!(), session!(), session!()] do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :claim -> LiveBudget.hold(viewer, session.id, "tab")
          end
        end)
      end

    for _ <- tasks, do: assert_receive({:ready, _})
    Enum.each(tasks, &send(&1.pid, :claim))
    results = Task.await_many(tasks, 10_000)

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.count(results, &(&1 == {:error, :live_budget_exhausted})) == 2
    assert {:ok, %{available: 0}} = LiveBudget.status(viewer)
  end

  # Opened by the system, which spends nobody's budget.
  defp session! do
    {:ok, session} = Fixtures.open(Fixtures.context())
    session
  end
end
