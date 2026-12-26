defmodule ServiceRadar.TelemetryWriter.TraceSummaryRefreshHandler do
  @moduledoc """
  Consumes coalesced `serviceradar.writer.v1.TraceSummaryRefreshRequest` state
  inputs and enqueues `ServiceRadar.Jobs.RefreshTraceSummariesWorker`
  (add-rust-telemetry-writer task 6.6).

  Preserves the worker's disjoint-interval SQL (#7825) via
  `RefreshTraceSummariesWorker.upsert_sql/0` and clamps each coalesced refresh
  window to the one-hour catch-up bound (`3600` seconds) via
  `RefreshTraceSummariesWorker.clamp_warehouse_run_end/2`.
  """

  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker

  @max_catchup_span_seconds 3_600

  @doc "Maximum catch-up window span in seconds (1 hour)."
  @spec max_catchup_span_seconds() :: pos_integer()
  def max_catchup_span_seconds, do: @max_catchup_span_seconds

  @doc """
  Delegates to `RefreshTraceSummariesWorker.upsert_sql/0` so the disjoint-
  interval SQL (#7825) remains defined in exactly one place.
  """
  @spec upsert_sql() :: String.t()
  def upsert_sql, do: RefreshTraceSummariesWorker.upsert_sql()

  @doc """
  Normalizes one `TraceSummaryRefreshRequest` payload map into UTC `DateTime`
  bounds clamped to the one-hour catch-up limit.
  """
  @spec normalize_request(map()) :: {:ok, map()} | {:error, term()}
  def normalize_request(%{} = request) do
    with {:ok, window_start} <- parse_ns(fetch(request, :window_start_ns)),
         {:ok, raw_end} <- parse_ns(fetch(request, :window_end_ns)) do
      window_end =
        if DateTime.before?(raw_end, window_start) do
          window_start
        else
          clamp_window_end(window_start, raw_end)
        end

      trace_ids =
        request
        |> fetch(:trace_ids)
        |> normalize_trace_ids()

      reason =
        case fetch(request, :reason) do
          value when is_binary(value) -> String.trim(value)
          _ -> ""
        end

      {:ok,
       %{
         window_start: window_start,
         window_end: window_end,
         trace_ids: trace_ids,
         reason: reason
       }}
    end
  end

  def normalize_request(_), do: {:error, :invalid_request}

  @doc """
  Coalesces a batch of `TraceSummaryRefreshRequest` entries into one bounded
  request, discarding invalid entries and clamping the span to 1 hour.
  """
  @spec coalesce_requests([map()]) :: {:ok, map()} | :empty
  def coalesce_requests(requests) when is_list(requests) do
    normalized =
      Enum.flat_map(requests, fn req ->
        case normalize_request(req) do
          {:ok, item} -> [item]
          {:error, _} -> []
        end
      end)

    case normalized do
      [] ->
        :empty

      items ->
        window_start =
          items
          |> Enum.map(& &1.window_start)
          |> Enum.min(DateTime)

        raw_end =
          items
          |> Enum.map(& &1.window_end)
          |> Enum.max(DateTime)

        trace_ids =
          items
          |> Enum.flat_map(& &1.trace_ids)
          |> Enum.uniq()

        reasons =
          items
          |> Enum.map(& &1.reason)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        {:ok,
         %{
           window_start: window_start,
           window_end: clamp_window_end(window_start, raw_end),
           trace_ids: trace_ids,
           reasons: reasons,
           request_count: length(items)
         }}
    end
  end

  @doc """
  Coalesces a batch of refresh requests and enqueues the existing
  `RefreshTraceSummariesWorker` at most once per non-empty batch.

  Accepts `:enqueue_fun` (`(() -> {:ok, term()} | {:error, term()})`) for
  unit testing without Oban.
  """
  @spec handle_batch([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def handle_batch(requests, opts \\ []) when is_list(requests) do
    enqueue_fun = Keyword.get(opts, :enqueue_fun, &RefreshTraceSummariesWorker.enqueue/0)

    case coalesce_requests(requests) do
      :empty ->
        {:ok, %{status: :noop, coalesced_count: 0}}

      {:ok, coalesced} ->
        case enqueue_fun.() do
          {:ok, job} ->
            {:ok,
             %{
               status: :enqueued,
               coalesced_count: coalesced.request_count,
               request: coalesced,
               job: job
             }}

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp clamp_window_end(window_start, target_end) do
    RefreshTraceSummariesWorker.clamp_warehouse_run_end(window_start, target_end)
  end

  defp parse_ns(ns) when is_integer(ns) and ns >= 0 do
    DateTime.from_unix(ns, :nanosecond)
  end

  defp parse_ns(_), do: {:error, :invalid_timestamp_ns}

  defp normalize_trace_ids(ids) when is_list(ids) do
    ids
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_trace_ids(_), do: []

  defp fetch(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
