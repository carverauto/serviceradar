defmodule ServiceRadarAgentGateway.DistributionTestHelpers do
  @moduledoc """
  Make the test VM a distributed node for one test.

  `:net_kernel.stop/0` can return before the VM has given up its node name. The VM drops the
  name after the net kernel process exits, on a scheduler's auxiliary work queue, and stop
  itself waits only one second for that process. Until then `Node.alive?/0` is still true. A
  test that starts in that gap and checks only `Node.alive?/0` skips starting distribution,
  and the node then goes away underneath it: `Node.connect/1` answers `:ignored`, which is
  truthy, and `Node.list/0` stays empty.

  The VM reports the end of the node as a `:nodedown` for its own name, so `start!/1` has the
  calling test wait for that message on exit, before the next test begins.

  Call this only from `async: false` modules: the node name belongs to the whole VM.
  """

  import ExUnit.Assertions

  @doc """
  Starts distribution under the short name `name`, unless the VM is already distributed, and
  stops it when the calling test exits.
  """
  @spec start!(atom()) :: :ok
  def start!(name) when is_atom(name) do
    if !Node.alive?() do
      {_output, 0} = System.cmd("epmd", ["-daemon"])
      {:ok, _pid} = :net_kernel.start([name, :shortnames])
      ExUnit.Callbacks.on_exit(&stop!/0)
    end

    :ok
  end

  defp stop! do
    node = node()
    :ok = :net_kernel.monitor_nodes(true)
    :ok = :net_kernel.stop()
    assert_receive {:nodedown, ^node}
    :ok = :net_kernel.monitor_nodes(false)
  end
end
