defmodule ServiceRadarWebNG.SRQL.ResourceContext.OriginatingAlerts do
  @moduledoc """
  Reads direct event-to-alert links for one authorized event page.
  Results are indexed by canonical event UUID, independent of device identity.
  The page resolver owns the shared deadline, call count and final byte budget.
  """

  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.EntityAccess

  @candidate_limit 200
  @item_limit 3

  @doc "Returns no family at all without access. The deadline is absolute monotonic milliseconds."
  def fetch(events, scope, deadline, query \\ &SRQL.query/2) when length(events) <= 20 do
    with :ok <- EntityAccess.authorize("in:events context:resource", scope),
         :ok <- EntityAccess.authorize("in:alerts", scope) do
      ids = events |> Enum.map(&uuid(&1["id"])) |> Enum.reject(&is_nil/1) |> Enum.uniq()
      read(ids, scope, deadline, query)
    else
      {:error, :forbidden} -> %{}
    end
  end

  defp read([], _, _, _), do: %{}

  defp read(ids, scope, deadline, query) do
    timeout = min(2000, deadline - System.monotonic_time(:millisecond))

    if timeout > 0 do
      statement = "in:alerts event_id:(#{Enum.join(ids, ",")}) sort:triggered_at:desc,id:desc limit:#{@candidate_limit}"

      [result] =
        [statement]
        |> Task.async_stream(
          fn srql ->
            try do
              query.(srql, %{scope: scope, limit: @candidate_limit})
            rescue
              _ -> {:error, :reader_error}
            catch
              :exit, _ -> {:error, :reader_error}
            end
          end,
          timeout: timeout,
          on_timeout: :kill_task
        )
        |> Enum.to_list()

      summarize(result, ids)
    else
      unavailable(ids, "deadline")
    end
  end

  defp summarize({:ok, {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => cursor}}}}, ids)
       when is_list(rows) and length(rows) <= @candidate_limit do
    links = Enum.map(rows, &link(&1, ids))

    if Enum.any?(links, &is_nil/1) do
      unavailable(ids, "reader_error")
    else
      grouped = Enum.group_by(links, &elem(&1, 0), &elem(&1, 1))
      Map.new(ids, fn id -> {id, family(Map.get(grouped, id, []), cursor)} end)
    end
  end

  defp summarize({:ok, {:error, :forbidden}}, _), do: %{}
  defp summarize({:exit, :timeout}, ids), do: unavailable(ids, "deadline")
  defp summarize(_, ids), do: unavailable(ids, "reader_error")

  defp link(%{"id" => id, "event_id" => parent, "triggered_at" => time}, ids) when is_binary(time) do
    event_id = uuid(parent)

    with true <- event_id in ids,
         alert_id when is_binary(alert_id) <- uuid(id),
         {:ok, at, _} <- DateTime.from_iso8601(time) do
      {event_id,
       %{
         "entity" => "alerts",
         "id" => alert_id,
         "time" => SRQL.encode_result_value(at),
         "relationship" => "originating_event"
       }}
    else
      _ -> nil
    end
  end

  defp link(_, _), do: nil

  defp uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp uuid(value) when is_binary(value) and byte_size(value) == 16 do
    case Ecto.UUID.load(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp uuid(_), do: nil

  defp family(items, cursor) do
    reasons = if is_nil(cursor), do: [], else: ["candidate_limit"]
    reasons = if length(items) > @item_limit, do: ["item_limit" | reasons], else: reasons

    %{
      "items" => Enum.take(items, @item_limit),
      "coverage" => if(reasons == [], do: "complete", else: "partial"),
      "reasons" => reasons
    }
  end

  defp unavailable(ids, reason) do
    Map.new(ids, &{&1, %{"coverage" => "unavailable", "items" => [], "reasons" => [reason]}})
  end
end
