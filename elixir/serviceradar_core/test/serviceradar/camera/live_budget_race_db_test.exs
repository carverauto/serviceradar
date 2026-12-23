defmodule ServiceRadar.Camera.LiveBudgetRaceDbTest do
  @moduledoc false
  # Unboxed: two opens only race on independent database connections.

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Camera.LiveBudget
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures

  @moduletag :integration
  @moduletag sandbox: :unboxed

  test "opens that race for the last slot admit exactly one" do
    viewer = %{id: Ecto.UUID.generate(), permissions: ["devices.cameras.view"]}
    {:ok, %{limit: limit}} = LiveBudget.status(viewer)

    for _ <- 1..(limit - 1)//1 do
      assert {:ok, _session} = Fixtures.open(Fixtures.context(), scope: %{user: viewer})
    end

    parent = self()

    tasks =
      for camera <- [Fixtures.context(), Fixtures.context(), Fixtures.context()] do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :open -> Fixtures.open(camera, scope: %{user: viewer})
          after
            5_000 -> flunk("open barrier not released")
          end
        end)
      end

    for _ <- tasks, do: assert_receive({:ready, _}, 5_000)
    Enum.each(tasks, &send(&1.pid, :open))
    results = Enum.map(tasks, &Task.await(&1, 10_000))

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :live_budget_exhausted})) == 2
    assert {:ok, %{available: 0}} = LiveBudget.status(viewer)
  end
end
