defmodule ServiceRadarWebNG.SRQL.ResourceContext.Batch do
  @moduledoc false

  # Deadlines are absolute monotonic milliseconds or `:infinity`, which sorts after every integer.
  def deadline(:infinity), do: :infinity
  def deadline(budget_ms), do: System.monotonic_time(:millisecond) + budget_ms

  # Each phase makes one non-recursive query, sharing the original deadline.
  def read(statement, %{deadline: deadline} = page) do
    remaining = remaining(deadline)

    if remaining > 0 do
      [result] =
        [statement]
        |> Task.async_stream(&run(&1, page), timeout: remaining, on_timeout: :kill_task)
        |> Enum.to_list()

      case result do
        {:ok, response} -> response
        {:exit, :timeout} -> {:error, :deadline}
        _ -> {:error, :reader_error}
      end
    else
      {:error, :deadline}
    end
  end

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: deadline - System.monotonic_time(:millisecond)

  defp run(statement, page) do
    page.query.(statement, %{scope: page.scope, limit: Map.get(page, :candidate_limit, 200), deadline: page.deadline})
  rescue
    _ -> {:error, :reader_error}
  catch
    _, _ -> {:error, :reader_error}
  end
end
