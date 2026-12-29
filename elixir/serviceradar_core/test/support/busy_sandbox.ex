defmodule ServiceRadar.TestSupport.BusySandbox do
  @moduledoc """
  Creates real queue timeouts without changing the integration Repo or its callers.
  The shared fixture's queue tolerates slow boot and can outlive an entire lane job.
  """

  import ExUnit.Assertions, only: [assert_receive: 2]
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias ServiceRadar.Repo

  def with_held_connection(fun) do
    connected = make_ref()

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         pool_size: 1,
         queue_target: 100,
         queue_interval: 100,
         connection_listeners: {[self()], connected}}
      )

    assert_receive {:connected, _connection, ^connected}, 10_000
    owner = Sandbox.start_owner!(repo, shared: true)

    try do
      hold_checkout(repo, fun)
    after
      Sandbox.stop_owner(owner)
    end
  end

  # Dynamic repos are process-local, including in a lane worker.
  def with_repo(repo, fun) do
    previous = Repo.put_dynamic_repo(repo)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  defp hold_checkout(repo, fun) do
    parent = self()

    holder =
      Task.async(fn ->
        Repo.put_dynamic_repo(repo)

        Repo.checkout(fn ->
          send(parent, {:sandbox_held, self()})

          receive do
            :release_sandbox -> :ok
          end
        end)
      end)

    pid = holder.pid

    try do
      assert_receive {:sandbox_held, ^pid}, 5_000
      with_repo(repo, fn -> fun.(repo, pid) end)
    after
      send(pid, :release_sandbox)
      :ok = Task.await(holder, 5_000)
    end
  end
end
