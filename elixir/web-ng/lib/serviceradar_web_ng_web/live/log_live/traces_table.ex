defmodule ServiceRadarWebNGWeb.LogLive.TracesTable do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.ObservabilityPaths
  alias ServiceRadarWebNGWeb.TraceLive.Show

  attr(:id, :string, required: true)
  attr(:traces, :list, default: [])
  attr(:query, :string, default: "")
  attr(:limit, :integer, default: 20)
  attr(:timezone, :string, required: true)

  def traces_table(assigns) do
    {sort_field, sort_dir} = trace_sort_state(assigns.query)

    assigns =
      assigns
      |> assign(:sort_field, sort_field)
      |> assign(:sort_dir, sort_dir)

    ~H"""
    <div class="sr-ui-table-shell">
      <table id={@id} class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
        <thead>
          <tr>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-40">
              Time
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-40">
              Service
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60">
              Operation
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-24 text-right">
              <.link
                id={"#{@id}-sort-duration"}
                patch={traces_sort_href(@query, "duration_ms", @limit)}
                class="inline-flex items-center gap-1 hover:text-sr-brand"
                title="Sort by duration"
              >
                Duration
                <.icon
                  :if={@sort_field == "duration_ms"}
                  name={if @sort_dir == "asc", do: "hero-chevron-up", else: "hero-chevron-down"}
                  class="size-3"
                />
              </.link>
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-20 text-right">
              <.link
                id={"#{@id}-sort-spans"}
                patch={traces_sort_href(@query, "span_count", @limit)}
                class="inline-flex items-center gap-1 hover:text-sr-brand"
                title="Sort by span count"
              >
                Spans
                <.icon
                  :if={@sort_field == "span_count"}
                  name={if @sort_dir == "asc", do: "hero-chevron-up", else: "hero-chevron-down"}
                  class="size-3"
                />
              </.link>
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-24 text-right">
              Errors
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@traces == []}>
            <td colspan="6" class="text-sm text-sr-muted py-8 text-center">
              <%= if Panel.multi_span_active?(@query) do %>
                No multi-span traces found. Single-span traces are excluded by this filter.
              <% else %>
                No traces found.
              <% end %>
            </td>
          </tr>

          <%= for {trace, idx} <- Enum.with_index(@traces) do %>
            <% trace_path = trace_detail_path(trace) %>
            <tr
              id={"#{@id}-row-#{idx}"}
              class={["hover:bg-sr-subtle/40 transition-colors", trace_path && "cursor-pointer"]}
              phx-click={trace_path && JS.navigate(trace_path)}
            >
              <td class="whitespace-nowrap text-xs font-mono">
                <% time = Panel.timestamp_meta(Map.get(trace, "timestamp")) %>
                <.user_time
                  id={
                    "trace-time-#{@id}-row-#{Panel.signal_time_key(trace, ["trace_id", "span_id"], idx)}#{trace_day_key(trace)}"
                  }
                  value={time.value}
                  timezone={@timezone}
                  style={:full}
                  fallback={time.fallback}
                />
              </td>
              <td
                class="whitespace-nowrap text-xs truncate max-w-[14rem]"
                title={trace_service_name(trace)}
              >
                <ServicePicker.service_row_link
                  id={"#{@id}-row-#{idx}-service"}
                  name={trace_service_name(trace)}
                  tab="traces"
                  query={@query}
                />
              </td>
              <td class="text-xs truncate max-w-[28rem]" title={trace_operation_name(trace)}>
                {trace_operation_name(trace) || "—"}
              </td>
              <td class="whitespace-nowrap text-right">
                <% dur_ms = trace_duration_ms(trace) %>
                <span
                  class={[
                    "inline-flex min-w-[3.25rem] items-center justify-end rounded-md px-1.5 py-0.5 font-mono text-xs tabular-nums",
                    Panel.duration_ms_class(dur_ms)
                  ]}
                  title={Panel.duration_ms_title(dur_ms)}
                >
                  {Panel.format_duration_ms(dur_ms)}
                </span>
              </td>
              <td
                id={"#{@id}-row-#{idx}-spans"}
                class="whitespace-nowrap text-xs font-mono text-right"
              >
                {Map.get(trace, "span_count", 0) |> Panel.to_int()}
              </td>
              <td class="whitespace-nowrap text-xs font-mono text-right">
                <span class={error_count_class(trace_error_count(trace))}>
                  {trace_error_count(trace)}
                </span>
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  defp trace_sort_state(query) do
    case Regex.run(~r/(?:^|\s)sort:([A-Za-z0-9_]+)(?::(asc|desc))?(?=\s|$)/, to_string(query)) do
      [_, field] -> {field, "desc"}
      [_, field, dir] -> {field, dir}
      _ -> {nil, nil}
    end
  end

  defp traces_sort_href(query, field, _limit) do
    {current_field, current_dir} = trace_sort_state(query)
    dir = if current_field == field and current_dir == "desc", do: "asc", else: "desc"

    base =
      case Panel.strip_filter(to_string(query), "sort") do
        "" -> Panel.default_traces_query_base()
        cleaned -> cleaned
      end

    ObservabilityPaths.path(
      "traces",
      Panel.maybe_put_param(%{}, :q, base <> " sort:#{field}:#{dir}")
    )
  end

  defp trace_day_key(trace) do
    case Show.normalize_trace_day(Map.get(trace, "day")) do
      {:ok, day} -> "-d-#{Date.to_iso8601(day)}"
      :error -> ""
    end
  end

  defp error_count_class(count) when is_integer(count) and count > 0, do: "text-rose-600 dark:text-rose-400 font-bold"
  defp error_count_class(_), do: "text-sr-muted"

  defp trace_service_name(trace) do
    Panel.normalize_string(Map.get(trace, "root_service_name")) ||
      Panel.normalize_string(Map.get(trace, "service_name")) ||
      first_service(Map.get(trace, "service_set"))
  end

  # Orphan traces (no exported root span) can have a NULL root_service_name in
  # the summary, but service_set still records the services seen on the trace.
  # Fall back to the first known service so the list never renders a blank.
  defp first_service(services) when is_list(services) do
    Enum.find_value(services, fn svc -> Panel.normalize_string(svc) end)
  end

  defp first_service(_), do: nil

  defp trace_operation_name(trace) do
    Panel.normalize_string(Map.get(trace, "root_span_name")) ||
      Panel.normalize_string(Map.get(trace, "span_name")) ||
      Panel.normalize_string(Map.get(trace, "name"))
  end

  defp trace_duration_ms(trace) do
    cond do
      is_number(Map.get(trace, "duration_ms")) ->
        Map.get(trace, "duration_ms")

      is_number(Map.get(trace, "end_time_unix_nano")) and is_number(Map.get(trace, "start_time_unix_nano")) ->
        (Map.get(trace, "end_time_unix_nano") - Map.get(trace, "start_time_unix_nano")) / 1_000_000

      true ->
        nil
    end
  end

  defp trace_error_count(trace) do
    cond do
      Map.has_key?(trace, "error_count") ->
        trace |> Map.get("error_count", 0) |> Panel.to_int()

      Panel.to_int(Map.get(trace, "status_code")) == 2 ->
        1

      true ->
        0
    end
  end

  # A StarRocks summary row carries its fixed partition `day`; the link carries
  # it so trace detail can bound its summary lookup and open this exact row.
  defp trace_detail_path(trace) do
    case Show.normalize_trace_id(Map.get(trace, "trace_id")) do
      {:ok, trace_id} ->
        case Show.normalize_trace_day(Map.get(trace, "day")) do
          {:ok, day} -> "/observability/traces/#{trace_id}?day=#{Date.to_iso8601(day)}"
          :error -> "/observability/traces/#{trace_id}"
        end

      :error ->
        nil
    end
  end
end
