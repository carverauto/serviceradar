defmodule ServiceRadarWebNGWeb.EventLive.Show.Data do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadarWebNGWeb.EventLive.Show.Payload
  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation
  alias ServiceRadarWebNGWeb.Observability.ResourceDetail
  alias ServiceRadarWebNGWeb.SnmpDisplay
  alias ServiceRadarWebNGWeb.SRQL.Builder

  require Ash.Query

  # Side stream only — must not drive the main Observability events list limit.
  @stream_page_size 10

  def page_size, do: @stream_page_size

  def load_event(result) do
    case result do
      {:ok, %{"results" => [event | _]}} when is_map(event) ->
        {event, nil}

      {:ok, %{"results" => []}} ->
        {nil, "Event not found. Note: Event detail view requires event_id field support."}

      {:ok, _other} ->
        {nil, "Unexpected response format"}

      {:error, reason} ->
        error_msg = Presentation.format_error(reason)

        if String.contains?(error_msg, "unsupported filter") do
          {nil, "Event detail view is not available - the events entity does not support filtering by id."}
        else
          {nil, "Failed to load event: #{error_msg}"}
        end
    end
  end

  # A linked event can be older than the default window, such as a delivery
  # whose provider time predates its relay, so a miss retries by id alone.
  def read_detail(detail_query, event_id, scope) do
    read = fn query ->
      ResourceDetail.read("events", query <> " limit:1", scope, &srql_module().query(&1, &2))
    end

    case read.(detail_query) do
      {{:ok, %{"results" => []}}, _} when is_binary(event_id) ->
        read.(~s|in:events id:"#{Presentation.escape_value(event_id)}"|)

      found ->
        found
    end
  end

  # Query that pinpoints the open event (SRQL chrome / re-run from detail).
  def detail_query_for_event(event_id) when is_binary(event_id) do
    ~s|in:events id:"#{Presentation.escape_value(event_id)}" time:last_7d|
  end

  def detail_query_for_event(_), do: "in:events time:last_7d"

  # Related stream for the left rail — host/provider context, not the single-id lookup.
  def stream_query_for_event(%{} = event) do
    host = Map.get(event, "host")
    provider = Map.get(event, "log_provider")

    cond do
      is_binary(host) and String.trim(host) != "" ->
        ~s|in:events host:"#{Presentation.escape_value(host)}" time:last_7d sort:time:desc|

      is_binary(provider) and String.trim(provider) != "" ->
        ~s|in:events log_provider:"#{Presentation.escape_value(provider)}" time:last_7d sort:time:desc|

      true ->
        "in:events time:last_7d sort:time:desc"
    end
  end

  def stream_query_for_event(_), do: "in:events time:last_7d sort:time:desc"

  def load_stream_into_socket(socket, cursor, page) do
    query = socket.assigns.stream_query || stream_query_for_event(socket.assigns.event)

    {stream, next_cursor, prev_cursor} =
      load_stream_page(
        query,
        socket.assigns.event,
        socket.assigns.event_id,
        cursor,
        socket.assigns.current_scope
      )

    socket
    |> assign(:stream_entries, stream)
    |> assign(:stream_cursor, cursor)
    |> assign(:stream_next_cursor, next_cursor)
    |> assign(:stream_prev_cursor, prev_cursor)
    |> assign(:stream_page, page)
  end

  def load_stream_page(query, event, selected_id, cursor, scope) when is_binary(query) do
    opts =
      if is_binary(cursor) and cursor != "" do
        %{limit: @stream_page_size, cursor: cursor, scope: scope}
      else
        %{limit: @stream_page_size, scope: scope}
      end

    case srql_module().query(strip_embedded_limit(query), opts) do
      {:ok, %{"results" => results} = resp} when is_list(results) ->
        entries = results |> Enum.with_index() |> Enum.map(fn {row, idx} -> stream_entry(row, idx) end)

        entries =
          if is_nil(cursor) and is_map(event) do
            ensure_selected_in_stream(entries, event, selected_id)
          else
            entries
          end

        pag = Map.get(resp, "pagination") || %{}
        next_c = Map.get(pag, "next_cursor") || Map.get(pag, :next_cursor)
        prev_c = Map.get(pag, "prev_cursor") || Map.get(pag, :prev_cursor)
        {entries, next_c, prev_c}

      _ ->
        {[], nil, nil}
    end
  end

  def load_stream_page(_, event, selected_id, cursor, scope) when is_map(event) do
    load_stream_page(stream_query_for_event(event), event, selected_id, cursor, scope)
  end

  def load_stream_page(_, _, _, _, _), do: {[], nil, nil}

  def refresh_stream_from_srql(socket) do
    raw =
      case Map.get(socket.assigns.srql || %{}, :query) do
        q when is_binary(q) -> String.trim(q)
        _ -> ""
      end

    fallback = socket.assigns.stream_query || stream_query_for_event(socket.assigns.event)

    query =
      if raw != "" and String.contains?(raw, "in:events") do
        strip_embedded_limit(raw)
      else
        fallback
      end

    apply_stream_query(socket, query)
  end

  def apply_stream_query(socket, raw_query) when is_binary(raw_query) do
    fallback = socket.assigns.stream_query || stream_query_for_event(socket.assigns.event)
    trimmed = String.trim(raw_query)

    query =
      if trimmed != "" and String.contains?(trimmed, "in:events") do
        strip_embedded_limit(trimmed)
      else
        fallback
      end

    {stream, next_cursor, prev_cursor} =
      load_stream_page(
        query,
        socket.assigns.event,
        socket.assigns.event_id,
        nil,
        socket.assigns.current_scope
      )

    socket
    |> assign(:stream_entries, stream)
    |> assign(:stream_query, query)
    |> assign(:stream_cursor, nil)
    |> assign(:stream_next_cursor, next_cursor)
    |> assign(:stream_prev_cursor, prev_cursor)
    |> assign(:stream_page, 1)
    |> assign(:stream_severity, "all")
  end

  defp strip_embedded_limit(query) when is_binary(query) do
    query
    |> String.replace(~r/\s*limit:\d+\b/i, "")
    |> String.trim()
  end

  def prefill_srql_bar(socket, query, uri, event_id) when is_binary(query) do
    page_path =
      case uri do
        path when is_binary(path) and path != "" ->
          URI.parse(uri).path || "/events/#{event_id}"

        _ ->
          "/events/#{event_id}"
      end

    srql =
      socket.assigns.srql
      |> Map.merge(%{
        enabled: true,
        entity: "events",
        query: query,
        draft: query,
        page_path: page_path,
        error: nil,
        loading: false
      })
      |> sync_builder_state(query)

    assign(socket, :srql, srql)
  end

  defp sync_builder_state(srql, query) do
    case Builder.parse(query) do
      {:ok, builder} ->
        Map.merge(srql, %{builder: builder, builder_supported: true, builder_sync: true})

      {:error, _reason} ->
        Map.merge(srql, %{builder_supported: false, builder_sync: false})
    end
  end

  defp stream_entry(event, idx) when is_map(event) do
    id = Presentation.entry_id(event, idx)

    %{
      id: id,
      dom_id: "event-entry-#{idx}",
      href: ~p"/events/#{id}",
      severity: Map.get(event, "severity"),
      secondary: Map.get(event, "host") || Map.get(event, "log_provider") || "—",
      timestamp: Map.get(event, "time") || Map.get(event, "event_timestamp") || Map.get(event, "timestamp"),
      preview: event |> SnmpDisplay.event() |> Presentation.event_message() |> Presentation.message_preview()
    }
  end

  defp ensure_selected_in_stream(entries, event, selected_id) do
    if Enum.any?(entries, &(&1.id == selected_id)) do
      entries
    else
      [stream_entry(Map.put(event, "id", selected_id), "selected") | entries]
    end
  end

  def page_title_for(%{} = event, event_id) do
    case Presentation.event_headline(SnmpDisplay.event(event)) do
      nil -> "Event · #{String.slice(to_string(event_id), 0, 8)}"
      title -> title
    end
  end

  def page_title_for(_, event_id), do: "Event · #{String.slice(to_string(event_id), 0, 8)}"

  def stream_context_label(%{} = event) do
    Map.get(event, "host") || Map.get(event, "log_provider") || Map.get(event, "source")
  end

  def build_related(nil, _scope, _context), do: %{log_id: nil, alert: nil, triggering_event_id: nil}

  def build_related(event, scope, context) when is_map(event) do
    %{
      log_id: event |> log_id_from_event() |> existing_log_id(scope),
      alert: if(is_nil(context), do: fetch_alert(event, scope)),
      triggering_event_id: triggering_event_id(event)
    }
  end

  # A stateful rule's fired event records the event that set it off in its
  # diagnostics. Without a link to it the fired event is a dead end: the device,
  # the metric and the reason all live on the triggering event.
  defp triggering_event_id(event) do
    Enum.find(
      [
        Payload.nested_value(event, ["metadata", "serviceradar", "diagnostics", "source", "source_event_id"]),
        Payload.nested_value(event, ["unmapped", "source_event_id"])
      ],
      fn id -> is_binary(id) and id != "" and id != Map.get(event, "id") end
    )
  end

  defp log_id_from_event(event) do
    metadata = Map.get(event, "metadata") || Map.get(event, :metadata) || %{}
    serviceradar = Map.get(metadata, "serviceradar") || Map.get(metadata, :serviceradar) || %{}

    Map.get(serviceradar, "source_log_id") || Map.get(serviceradar, :source_log_id)
  end

  defp existing_log_id(nil, _scope), do: nil
  defp existing_log_id("", _scope), do: nil

  defp existing_log_id(log_id, scope) when is_binary(log_id) do
    query = "in:logs id:\"#{Presentation.escape_value(log_id)}\" time:last_24h limit:1"

    case srql_module().query(query, %{scope: scope}) do
      {:ok, %{"results" => [_log | _]}} -> log_id
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp fetch_alert(event, scope) do
    event_id = Map.get(event, "id") || Map.get(event, "event_id")
    event_time = event_time_from_event(event)

    if is_binary(event_id) do
      query =
        Alert
        |> Ash.Query.for_read(:read, %{})
        |> Ash.Query.filter(event_id == ^event_id)
        |> maybe_filter_event_time(event_time)

      case Ash.read(query, scope: scope) do
        {:ok, %Ash.Page.Keyset{results: [alert | _]}} -> alert
        {:ok, [alert | _]} -> alert
        _ -> nil
      end
    end
  end

  def event_time_from_event(event) do
    case Map.get(event, "time") || Map.get(event, "event_timestamp") ||
           Map.get(event, "timestamp") do
      %DateTime{} = dt -> dt
      value when is_binary(value) -> parse_datetime(value)
      _ -> nil
    end
  end

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp maybe_filter_event_time(query, nil), do: query

  defp maybe_filter_event_time(query, %DateTime{} = event_time) do
    Ash.Query.filter(query, event_time == ^event_time)
  end

  def srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end
end
