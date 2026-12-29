defmodule ServiceRadar.TestSupport.SandboxTasks do
  @moduledoc "Wait for shared database users to finish before releasing their sandbox owner."

  @dependency_dispatcher_drain_timeout_ms 30_000
  @dependency_dispatcher_registry_poll_ms 10
  @result_coordination_drain_timeout_ms 70_000
  @result_coordination_registry_poll_ms 10

  @doc false
  def drain_dependency_dispatcher_tasks do
    supervisor = ServiceRadar.AgentConfig.DependencyDispatcher.TaskSupervisor

    if Process.whereis(supervisor) do
      deadline =
        System.monotonic_time(:millisecond) + @dependency_dispatcher_drain_timeout_ms

      await_empty_dependency_dispatcher(supervisor, deadline)
    else
      :ok
    end
  end

  defp await_empty_dependency_dispatcher(supervisor, deadline) do
    case supervisor_children(supervisor) do
      :supervisor_gone ->
        :ok

      [] ->
        :ok

      children ->
        if remaining_timeout(deadline) == 0 do
          raise "agent config dependency dispatcher did not drain: #{inspect(children)}"
        end

        receive do
        after
          min(@dependency_dispatcher_registry_poll_ms, remaining_timeout(deadline)) -> :ok
        end

        await_empty_dependency_dispatcher(supervisor, deadline)
    end
  end

  @doc false
  def drain_result_coordination_tasks do
    supervisor = ServiceRadar.AgentCommands.ResultCoordinationTaskSupervisor

    if Process.whereis(supervisor) do
      deadline = System.monotonic_time(:millisecond) + @result_coordination_drain_timeout_ms
      await_empty_result_coordination(supervisor, deadline)
    else
      :ok
    end
  end

  # Both drains above check `Process.whereis/1` ONCE, then poll for up to a
  # minute with a sleep between iterations. `Task.Supervisor.children/1` is a
  # `GenServer.call`, so a supervisor that goes away inside that window exits the
  # caller with `:noproc` -- and these run from `on_exit`, so the exit lands on
  # the test rather than on the drain. That is what made
  # ServiceRadar.Edge.AgentCommandBusTest fail intermittently in the serial_5
  # integration lane:
  #
  #     ** (exit) exited in: GenServer.call(...ResultCoordinationTaskSupervisor,
  #                                         :which_children, :infinity)
  #         ** (EXIT) no process
  #
  # A supervisor that no longer exists has nothing left to drain, which is the
  # success condition -- so report it as one. Matching the `{GenServer, :call, _}`
  # shape keeps this to a failed call and lets any other exit through.
  defp supervisor_children(supervisor) do
    Task.Supervisor.children(supervisor)
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> :supervisor_gone
  end

  defp await_empty_result_coordination(supervisor, deadline) do
    case supervisor_children(supervisor) do
      :supervisor_gone ->
        :ok

      [] ->
        :ok

      children ->
        if remaining_timeout(deadline) == 0 do
          raise "agent command result coordination did not drain: #{inspect(children)}"
        end

        receive do
        after
          min(@result_coordination_registry_poll_ms, remaining_timeout(deadline)) -> :ok
        end

        await_empty_result_coordination(supervisor, deadline)
    end
  end

  defp remaining_timeout(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end
end
