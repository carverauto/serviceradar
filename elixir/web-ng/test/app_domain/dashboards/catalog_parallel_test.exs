defmodule ServiceRadarWebNG.Dashboards.CatalogParallelTest do
  @moduledoc """
  Database-free contracts for dashboard catalog parallel execution and
  zero-query short-circuits.
  """
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNGWeb.DashboardHubLive.Items

  @moduletag :db_free

  test "empty favorites short-circuit without touching the database" do
    assert Catalog.favorites(%{}, [], [], -2) == %{
             authored: %{entries: [], page: 0, more?: false},
             packages: %{entries: [], page: 0, more?: false}
           }
  end

  test "invalid folder ids return :not_found without touching the database" do
    assert {:error, :not_found} = Items.load(%{}, %{folder_id: "not-a-uuid", page: 0})
    assert {:error, :not_found} = Items.load(%{}, %{folder_id: 123, page: 0})
  end

  test "parallel/1 handles empty and single-entry task lists in the caller" do
    assert Catalog.parallel([]) == %{}
    caller = self()
    assert Catalog.parallel(only: fn -> self() end) == %{only: caller}
  end

  test "parallel/1 runs multiple tasks concurrently" do
    barrier =
      spawn_link(fn ->
        receive do
          {:arrived, pid1} ->
            receive do
              {:arrived, pid2} ->
                send(pid1, :go)
                send(pid2, :go)
            after
              200 -> send(pid1, :timed_out)
            end
        end
      end)

    wait = fn ->
      send(barrier, {:arrived, self()})

      receive do
        msg -> msg
      after
        500 -> :timed_out
      end
    end

    assert Catalog.parallel(first: wait, second: wait) == %{first: :go, second: :go}
  end

  test "parallel/1 re-raises task exceptions and waits for siblings" do
    parent = self()

    assert_raise RuntimeError, "boom", fn ->
      Catalog.parallel(
        failing: fn -> raise "boom" end,
        sibling: fn ->
          send(parent, :sibling_finished)
          :ok
        end
      )
    end

    assert_received :sibling_finished
  end
end
