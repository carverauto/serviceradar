defmodule ServiceRadarWebNGWeb.AlertLive.Show.StreamData do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Observability.EventTitle
  alias ServiceRadarWebNGWeb.AlertLive.Show.Actions
  alias ServiceRadarWebNGWeb.AlertLive.Show.Groups
  alias ServiceRadarWebNGWeb.AlertLive.Show.Presentation
  alias ServiceRadarWebNGWeb.SnmpDisplay
  alias ServiceRadarWebNGWeb.SRQL.Builder

  @stream_page_size 10

  def page_size, do: @stream_page_size

  def detail_query_for_alert(alert_id) when is_binary(alert_id) do
    ~s|in:alerts id:"#{Presentation.escape_value(alert_id)}"|
  end

  def detail_query_for_alert(_), do: "in:alerts"

  def stream_query_for_alert(%{} = alert) do
    status = Map.get(alert, "status")

    if is_binary(status) and String.trim(status) != "" do
      ~s|in:alerts status:"#{Presentation.escape_value(status)}" time:last_7d sort:timestamp:desc|
    else
      "in:alerts time:last_7d sort:timestamp:desc"
    end
  end

  def stream_query_for_alert(_), do: "in:alerts time:last_7d sort:timestamp:desc"

  def load_stream_into_socket(socket, cursor, page) do
    query = socket.assigns.stream_query || stream_query_for_alert(socket.assigns.alert)

    {stream, next_cursor, prev_cursor} =
      load_stream_page(
        query,
        socket.assigns.alert,
        socket.assigns.alert_id,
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

  def load_stream_page(query, alert, selected_id, cursor, scope) when is_binary(query) do
    opts =
      if is_binary(cursor) and cursor != "" do
        %{limit: @stream_page_size, cursor: cursor, scope: scope}
      else
        %{limit: @stream_page_size, scope: scope}
      end

    case Actions.srql_module().query(strip_embedded_limit(query), opts) do
      {:ok, %{"results" => results} = resp} when is_list(results) ->
        entries = results |> Enum.with_index() |> Enum.map(fn {row, idx} -> stream_entry(row, idx) end)

        entries =
          if is_nil(cursor) and is_map(alert) do
            ensure_selected_in_stream(entries, alert, selected_id)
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

  def load_stream_page(_, alert, selected_id, cursor, scope) when is_map(alert) do
    load_stream_page(stream_query_for_alert(alert), alert, selected_id, cursor, scope)
  end

  def load_stream_page(_, _, _, _, _), do: {[], nil, nil}

  def refresh_stream_from_srql(socket) do
    raw =
      case Map.get(socket.assigns.srql || %{}, :query) do
        q when is_binary(q) -> String.trim(q)
        _ -> ""
      end

    fallback = socket.assigns.stream_query || stream_query_for_alert(socket.assigns.alert)

    query =
      if raw != "" and String.contains?(raw, "in:alerts") do
        strip_embedded_limit(raw)
      else
        fallback
      end

    apply_stream_query(socket, query)
  end

  def apply_stream_query(socket, raw_query) when is_binary(raw_query) do
    fallback = socket.assigns.stream_query || stream_query_for_alert(socket.assigns.alert)
    trimmed = String.trim(raw_query)

    query =
      if trimmed != "" and String.contains?(trimmed, "in:alerts") do
        strip_embedded_limit(trimmed)
      else
        fallback
      end

    {stream, next_cursor, prev_cursor} =
      load_stream_page(
        query,
        socket.assigns.alert,
        socket.assigns.alert_id,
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

  def prefill_srql_bar(socket, query, uri, alert_id) when is_binary(query) do
    page_path =
      case uri do
        path when is_binary(path) and path != "" ->
          URI.parse(uri).path || "/alerts/#{alert_id}"

        _ ->
          "/alerts/#{alert_id}"
      end

    srql =
      (socket.assigns[:srql] || %{})
      |> Map.merge(%{
        enabled: true,
        entity: "alerts",
        query: query,
        draft: query,
        page_path: page_path,
        error: nil,
        loading: false,
        builder_available: true,
        builder_open: false
      })
      |> sync_builder_state(query)

    assign(socket, :srql, srql)
  end

  defp sync_builder_state(srql, query) do
    case Builder.parse(query) do
      {:ok, builder} ->
        Map.merge(srql, %{
          builder: builder,
          builder_available: true,
          builder_supported: true,
          builder_sync: true
        })

      {:error, _reason} ->
        Map.merge(srql, %{
          builder_available: true,
          builder_supported: false,
          builder_sync: false
        })
    end
  end

  defp stream_entry(alert, idx) when is_map(alert) do
    id = Presentation.entry_id(alert, idx)
    title = SnmpDisplay.line(EventTitle.alert_title(alert))

    %{
      id: id,
      dom_id: "alert-entry-#{idx}",
      href: ~p"/alerts/#{id}",
      severity: Map.get(alert, "severity"),
      secondary: Groups.stream_secondary(alert),
      timestamp: Presentation.alert_timestamp_value(alert),
      preview: Presentation.message_preview(title)
    }
  end

  defp ensure_selected_in_stream(entries, alert, selected_id) do
    if Enum.any?(entries, &(&1.id == selected_id)) do
      entries
    else
      [stream_entry(Map.put(alert, "id", selected_id), "selected") | entries]
    end
  end

  def page_title_for(%{} = alert, alert_id) do
    case SnmpDisplay.line(EventTitle.alert_title(alert)) do
      title when is_binary(title) and title != "" -> title
      _ -> "Alert · #{String.slice(to_string(alert_id), 0, 8)}"
    end
  end

  def page_title_for(_, alert_id), do: "Alert · #{String.slice(to_string(alert_id), 0, 8)}"

  def stream_context_label(%{} = alert) do
    Map.get(alert, "status") || Map.get(alert, "source_type")
  end
end
