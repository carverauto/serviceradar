defmodule ServiceRadarWebNG.SRQL.ResourceContext.Batch do
  @moduledoc false

  # Each phase makes one non-recursive query, sharing the original deadline.
  def read(statement, %{deadline: deadline} = page) do
    remaining = deadline - System.monotonic_time(:millisecond)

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

  defp run(statement, page) do
    page.query.(statement, %{scope: page.scope, limit: Map.get(page, :candidate_limit, 200), deadline: page.deadline})
  rescue
    _ -> {:error, :reader_error}
  catch
    _, _ -> {:error, :reader_error}
  end
end
