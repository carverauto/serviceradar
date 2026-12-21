defmodule ServiceRadar.Inventory.DeviceGroupMoveDbTest do
  @moduledoc """
  Two opposite device group moves (A under B, B under A) racing in separate
  transactions must not together store a cycle: the second move has to see the
  first one's committed result and be refused.

  Unboxed because the race needs two real, separately committing transactions.
  Every group this test creates carries its marker and is deleted in `on_exit`.
  """
  use ServiceRadar.DataCase, async: false

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Inventory.DeviceGroup
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @moduletag sandbox: :unboxed

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    marker = "dg-move-#{System.unique_integer([:positive])}"
    on_exit(fn -> cleanup!(marker) end)
    %{marker: marker, system: SystemActor.system(:device_group_move_db_test)}
  end

  test "opposite concurrent moves: exactly one succeeds and no cycle is stored", ctx do
    a = group!(ctx.system, ctx.marker)
    b = group!(ctx.system, ctx.marker)
    test_pid = self()

    first =
      Task.async(fn ->
        Repo.transaction(fn ->
          send(test_pid, {:first_backend, backend_pid()})
          result = move(a, b.id, ctx.system)
          send(test_pid, {:first_moved, result})

          receive do
            :commit -> result
          after
            10_000 -> Repo.rollback(:timeout)
          end
        end)
      end)

    assert_receive {:first_backend, first_backend}, 10_000
    assert_receive {:first_moved, {:ok, _}}, 10_000

    second =
      Task.async(fn ->
        Repo.transaction(fn ->
          send(test_pid, {:second_backend, backend_pid()})
          move(b, a.id, ctx.system)
        end)
      end)

    assert_receive {:second_backend, second_backend}, 10_000

    second_result =
      case await_or_blocked(second, second_backend, first_backend) do
        {:done, result} ->
          send(first.pid, :commit)
          result

        :blocked ->
          send(first.pid, :commit)
          Task.await(second, 10_000)
      end

    assert {:ok, {:ok, _}} = Task.await(first, 10_000)
    refute match?({:ok, {:ok, _}}, second_result)

    assert parent_id(a.id) == b.id
    assert is_nil(parent_id(b.id))
  end

  defp move(group, parent_id, system) do
    group
    |> Ash.Changeset.for_update(:update, %{parent_id: parent_id}, actor: system)
    |> Ash.update()
  end

  defp backend_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  # The second move either finishes on its own (it did not wait for the first
  # transaction) or its backend is seen blocked by the first one's backend.
  defp await_or_blocked(task, waiter, holder, attempts \\ 200)

  defp await_or_blocked(_task, _waiter, _holder, 0),
    do: flunk("second move neither finished nor waited")

  defp await_or_blocked(task, waiter, holder, attempts) do
    case Task.yield(task, 25) do
      {:ok, result} ->
        {:done, result}

      nil ->
        if blocked_by?(waiter, holder),
          do: :blocked,
          else: await_or_blocked(task, waiter, holder, attempts - 1)
    end
  end

  defp blocked_by?(waiter, holder) do
    sql = "SELECT $2::int = ANY(pg_blocking_pids($1::int))"
    %{rows: [[blocked]]} = Repo.query!(sql, [waiter, holder])
    blocked
  end

  defp parent_id(id) do
    Repo.one!(
      from(g in "device_groups",
        prefix: "platform",
        where: g.id == type(^id, Ecto.UUID),
        select: type(g.parent_id, Ecto.UUID)
      )
    )
  end

  defp group!(system, marker) do
    DeviceGroup
    |> Ash.Changeset.for_create(
      :create,
      %{name: "#{marker}-#{System.unique_integer([:positive])}"},
      actor: system
    )
    |> Ash.create!()
  end

  defp cleanup!(marker) do
    groups = from(g in "device_groups", prefix: "platform", where: like(g.name, ^"#{marker}-%"))
    Repo.update_all(groups, set: [parent_id: nil])
    Repo.delete_all(groups)
    refute Repo.exists?(groups)
    RBAC.invalidate_all_caches()
  end
end
