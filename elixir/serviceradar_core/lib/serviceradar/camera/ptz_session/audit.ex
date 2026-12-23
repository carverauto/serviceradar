defmodule ServiceRadar.Camera.PtzSession.Audit do
  @moduledoc """
  Writes a control session's `ServiceRadar.Camera.PtzAudit` rows from a task, so
  that no database write delays a stop. Only the "control taken" row is written
  by the session itself, before the agent is contacted.
  """

  alias ServiceRadar.Camera.PtzAudit
  alias ServiceRadar.Camera.PtzSession.Server

  require Logger

  @doc "Writes one row now. `opts` may carry `:record_audit`."
  @spec write(map(), keyword()) :: :ok | {:error, term()}
  def write(row, opts) do
    case Keyword.get(opts, :record_audit, &PtzAudit.record/1).(row) do
      {:ok, _row} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc "Writes rows in order from a task that outlives the session."
  @spec write_later([map()], keyword()) :: :ok
  def write_later(rows, opts) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Server.task_supervisor(), fn ->
        Enum.each(rows, &write_or_log(&1, opts))
      end)

    :ok
  end

  @doc "Records that control of a camera was refused."
  @spec refused(String.t(), String.t(), term(), keyword()) :: :ok
  def refused(camera_source_id, actor_id, reason, opts) do
    write_later(
      [
        %{
          camera_source_id: camera_source_id,
          event_kind: :refused,
          actor_id: actor_id,
          reason: reason_text(reason)
        }
      ],
      opts
    )
  end

  defp reason_text({:in_use, _controller}), do: "in_use"
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp write_or_log(row, opts) do
    with {:error, reason} <- write(row, opts) do
      Logger.error("A camera control audit row could not be written",
        camera_source_id: row.camera_source_id,
        event_kind: row.event_kind,
        reason: Exception.message(Ash.Error.to_error_class(reason))
      )
    end
  end
end
