defmodule ServiceRadarWebNGWeb.SRQL.DomainExplorer do
  @moduledoc """
  Shared shell, lifecycle helpers, tab bar, and summary visualization helpers for
  dedicated Tier 4 SRQL domain explorer LiveViews.

  All four domain explorers (`/inventory/virtualization`, `/inventory/software`,
  `/observability/horizon`, `/devices/identity`) reuse `SRQL.Page`,
  `SRQL.ResultPresenter`, `SRQL.ResultViewer`, and `SRQL.ResultDetailModal`
  through this module so there is zero duplicated table/modal/JSON logic.
  """
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage
  alias ServiceRadarWebNGWeb.SRQL.ResultPresenter
  alias ServiceRadarWebNGWeb.SRQL.ResultViewer

  require Phoenix.LiveView

  @default_limit 100
  @max_limit 100

  @doc "Default page limit for domain explorers."
  def default_limit, do: @default_limit

  @doc "Maximum page limit for domain explorers."
  def max_limit, do: @max_limit

  @doc "Initializes socket assigns for a domain explorer LiveView."
  def mount(socket, opts) do
    title = Keyword.fetch!(opts, :title)
    base_path = Keyword.fetch!(opts, :base_path)
    default_entity = Keyword.fetch!(opts, :default_entity)
    limit = Keyword.get(opts, :default_limit, @default_limit)

    {:ok,
     socket
     |> assign(:page_title, title)
     |> assign(:current_path, base_path)
     |> assign(:results, [])
     |> assign(:limit, limit)
     |> assign(:pagination_page, 1)
     |> assign(:selected_result, nil)
     |> assign(:series_rows, [])
     |> assign(:series_loading, false)
     |> assign(:series_error, nil)
     |> assign(:chart_mode, "auto")
     |> assign(:series_request_ref, nil)
     |> assign(:active_entity, default_entity)
     |> assign(:entity_meta, Catalog.entity(default_entity))
     |> assign(:query_shape, :rows)
     |> SRQLPage.init(default_entity, default_limit: limit)}
  end

  @doc "Syncs URL params (`?q=`), selects the active domain entity tab, and executes SRQL."
  def handle_params(socket, params, uri, opts) do
    allowed_entities = Keyword.fetch!(opts, :entities)
    default_entity = Keyword.fetch!(opts, :default_entity)
    limit = Keyword.get(opts, :default_limit, @default_limit)
    max_limit = Keyword.get(opts, :max_limit, @max_limit)

    entity = resolve_active_entity(Map.get(params, "q"), allowed_entities, default_entity)
    effective_params = ensure_query_param(params, entity, limit)
    entity_meta = Catalog.entity(entity)

    socket =
      socket
      |> clear_detail_state()
      |> assign(:active_entity, entity)
      |> assign(:entity_meta, entity_meta)
      |> SRQLPage.init(entity, default_limit: limit)
      |> SRQLPage.load_list(effective_params, uri, :results,
        default_limit: limit,
        max_limit: max_limit
      )

    shape = SRQLPage.query_shape(socket.assigns.srql.query)
    {:noreply, assign(socket, :query_shape, shape)}
  end

  @doc "Handles modal events locally and delegates all SRQL events to `SRQLPage`."
  def handle_event(socket, "open_srql_result_detail", %{"index" => raw_index}, _base_path) do
    with {idx, ""} <- Integer.parse(to_string(raw_index)),
         row when is_map(row) <- Enum.at(socket.assigns.results, idx) do
      socket =
        socket
        |> assign(:selected_result, %{index: idx, row: row})
        |> assign(:chart_mode, "auto")
        |> assign(:series_rows, [])
        |> assign(:series_error, nil)
        |> maybe_fetch_series(row)

      {:noreply, socket}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(socket, "close_srql_result_detail", _params, _base_path) do
    {:noreply, clear_detail_state(socket)}
  end

  def handle_event(socket, "select_srql_result_chart_mode", %{"mode" => mode}, _base_path) do
    {:noreply, assign(socket, :chart_mode, ResultPresenter.normalize_chart_mode(mode))}
  end

  def handle_event(socket, event, params, base_path) do
    {:noreply, SRQLPage.handle_event(socket, event, params, fallback_path: base_path)}
  end

  @doc "Handles async metric series fetch results for the detail modal."
  def handle_async(socket, {:srql_result_series, ref}, {:ok, {:ok, rows}}) do
    if socket.assigns.series_request_ref == ref do
      {:noreply,
       socket
       |> assign(:series_rows, rows)
       |> assign(:series_loading, false)
       |> assign(:series_error, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(socket, {:srql_result_series, ref}, {:ok, {:error, reason}}) do
    if socket.assigns.series_request_ref == ref do
      {:noreply,
       socket
       |> assign(:series_loading, false)
       |> assign(:series_error, to_string(reason))}
    else
      {:noreply, socket}
    end
  end

  def handle_async(socket, {:srql_result_series, ref}, {:exit, _reason}) do
    if socket.assigns.series_request_ref == ref do
      {:noreply,
       socket
       |> assign(:series_loading, false)
       |> assign(:series_error, "series history request failed")}
    else
      {:noreply, socket}
    end
  end

  @doc """
  Builds a clean default SRQL query string for a domain entity tab, respecting
  blank `default_sort_field` entries (which preserve compound Rust defaults).
  """
  @spec default_query(String.t(), pos_integer()) :: String.t()
  def default_query(entity_id, limit \\ @default_limit) when is_binary(entity_id) do
    meta = Catalog.entity(entity_id)
    default_time = meta |> Map.get(:default_time, "") |> to_string() |> String.trim()
    default_sort = meta |> Map.get(:default_sort_field, "") |> to_string() |> String.trim()
    default_dir = meta |> Map.get(:default_sort_dir, "desc") |> to_string() |> String.trim()

    ["in:#{entity_id}"]
    |> maybe_append(default_time != "", "time:#{default_time}")
    |> maybe_append(default_sort != "", "sort:#{default_sort}:#{if default_dir == "", do: "desc", else: default_dir}")
    |> Kernel.++(["limit:#{limit}"])
    |> Enum.join(" ")
  end

  @doc "Builds a patch path switching to the given entity tab."
  @spec tab_href(String.t(), String.t(), pos_integer()) :: String.t()
  def tab_href(base_path, entity_id, limit \\ @default_limit) do
    base_path <> "?" <> URI.encode_query(%{"q" => default_query(entity_id, limit)})
  end

  @doc "Builds a patch path applying a scoped filter query on the given entity."
  @spec filter_href(String.t(), String.t(), String.t(), String.t(), pos_integer()) :: String.t()
  def filter_href(base_path, entity_id, field, value, limit \\ @default_limit) do
    escaped = value |> to_string() |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
    query = ~s(in:#{entity_id} #{field}:"#{escaped}" limit:#{limit})
    base_path <> "?" <> URI.encode_query(%{"q" => query})
  end

  @doc "Extracts the current user's timezone or defaults to `Etc/UTC`."
  def user_timezone(%{user: %{timezone: tz}}) when is_binary(tz) and tz != "", do: tz
  def user_timezone(_), do: "Etc/UTC"

  @doc "Counts occurrences of meaningful values for the first matching key per row."
  @spec count_by([map()], [String.t()], pos_integer()) :: [{String.t(), pos_integer()}]
  def count_by(rows, keys, limit \\ 10) when is_list(rows) and is_list(keys) do
    rows
    |> Enum.reduce(%{}, fn
      %{} = row, acc ->
        case first_meaningful_string(row, keys) do
          nil -> acc
          val -> Map.update(acc, val, 1, &(&1 + 1))
        end

      _, acc ->
        acc
    end)
    |> Enum.sort_by(fn {label, count} -> {-count, label} end)
    |> Enum.take(limit)
  end

  @doc "Counts distinct meaningful string values across rows for the given keys."
  @spec count_distinct([map()], [String.t()]) :: non_neg_integer()
  def count_distinct(rows, keys) when is_list(rows) and is_list(keys) do
    rows
    |> Enum.reduce(MapSet.new(), fn
      %{} = row, acc ->
        Enum.reduce(keys, acc, fn key, inner ->
          case meaningful_string(Map.get(row, key)) do
            nil -> inner
            val -> MapSet.put(inner, val)
          end
        end)

      _, acc ->
        acc
    end)
    |> MapSet.size()
  end

  @doc "Counts rows where the first matching key matches any case-insensitive value in `targets`."
  @spec count_matching([map()], [String.t()], [String.t()]) :: non_neg_integer()
  def count_matching(rows, keys, targets) when is_list(rows) do
    target_set = MapSet.new(targets, &String.downcase/1)

    Enum.count(rows, fn
      %{} = row ->
        case first_meaningful_string(row, keys) do
          nil -> false
          val -> MapSet.member?(target_set, String.downcase(val))
        end

      _ ->
        false
    end)
  end

  @doc "Counts rows where any of the given keys is boolean true."
  @spec count_truthy([map()], [String.t()]) :: non_neg_integer()
  def count_truthy(rows, keys) when is_list(rows) do
    Enum.count(rows, fn
      %{} = row ->
        Enum.any?(keys, fn key -> Map.get(row, key) in [true, "true", 1] end)

      _ ->
        false
    end)
  end

  @doc "Computes the arithmetic mean of numeric values found under `key`, or `nil`."
  @spec average_numeric([map()], String.t()) :: float() | nil
  def average_numeric(rows, key) when is_list(rows) and is_binary(key) do
    nums =
      Enum.flat_map(rows, fn
        %{} = row ->
          case parse_number(Map.get(row, key)) do
            {:ok, num} -> [num]
            :error -> []
          end

        _ ->
          []
      end)

    case nums do
      [] -> nil
      list -> Enum.sum(list) / length(list)
    end
  end

  @doc "Sums numeric values found under `key`."
  @spec sum_numeric([map()], String.t()) :: number()
  def sum_numeric(rows, key) when is_list(rows) and is_binary(key) do
    Enum.reduce(rows, 0, fn
      %{} = row, acc ->
        case parse_number(Map.get(row, key)) do
          {:ok, num} -> acc + num
          :error -> acc
        end

      _, acc ->
        acc
    end)
  end

  @doc "Builds a `<.dashboard_panel_chart>` bar chart map from `{label, count}` pairs."
  @spec bar_chart(String.t(), [{String.t(), number()}], String.t() | nil) :: map() | nil
  def bar_chart(name, pairs, unit \\ nil)
  def bar_chart(_name, [], _unit), do: nil

  def bar_chart(name, pairs, unit) when is_list(pairs) do
    points =
      Enum.map(pairs, fn {label, value} ->
        %{
          name: to_string(label),
          value: value,
          value_text: ResultPresenter.format_metric_value(value, unit).text,
          severity: nil
        }
      end)

    %{
      type: :axis,
      style: "bar",
      name: name,
      name_type: :string,
      unit: unit,
      points: points,
      thresholds: [],
      time_axis?: false,
      truncated?: false
    }
  end

  @doc "Builds a `<.dashboard_panel_chart>` gauge map from a bounded percentage or ratio."
  @spec gauge_chart(String.t(), number() | nil, keyword()) :: map() | nil
  def gauge_chart(label, value, opts \\ [])
  def gauge_chart(_label, nil, _opts), do: nil

  def gauge_chart(label, value, opts) when is_number(value) do
    max_val = Keyword.get(opts, :max, 100.0)
    unit = Keyword.get(opts, :unit, "%")
    context = Keyword.get(opts, :context, "Across returned rows")

    percent =
      if max_val > 0 do
        (value / max_val * 100.0) |> max(0.0) |> min(100.0) |> Float.round(1)
      else
        0.0
      end

    tone =
      Keyword.get_lazy(opts, :tone, fn ->
        cond do
          percent >= 85.0 -> "error"
          percent >= 65.0 -> "warning"
          true -> "success"
        end
      end)

    formatted = ResultPresenter.format_metric_value(Float.round(value * 1.0, 1), unit)

    %{
      type: :gauge,
      label: label,
      percent: percent,
      text: formatted.number_text,
      unit: formatted.unit_text,
      tone: tone,
      context: context,
      numerator_text: "#{label}: #{formatted.text}",
      denominator_text: "Scale: 0–#{ResultPresenter.format_metric_value(max_val, unit).text}"
    }
  end

  @doc "Extracts up to `limit` unique meaningful string values for drilldown chips."
  @spec distinct_values([map()], [String.t()], pos_integer()) :: [String.t()]
  def distinct_values(rows, keys, limit \\ 6) when is_list(rows) do
    rows
    |> Enum.flat_map(fn
      %{} = row ->
        case first_meaningful_string(row, keys) do
          nil -> []
          val -> [val]
        end

      _ ->
        []
    end)
    |> Enum.uniq()
    |> Enum.take(limit)
  end

  @doc "Formats a byte count with binary unit scaling (`KiB`/`MiB`/`GiB`/`TiB`)."
  @spec format_bytes(number()) :: String.t()
  def format_bytes(bytes) when is_number(bytes) do
    ResultPresenter.format_metric_value(bytes, "B").text
  end

  @doc "Formats a percentage value with `%` suffix."
  @spec format_percent(number() | nil) :: String.t()
  def format_percent(nil), do: "—"

  def format_percent(value) when is_number(value) do
    ResultPresenter.format_metric_value(Float.round(value * 1.0, 1), "%").text
  end

  @doc "Formats a decimal score or average."
  @spec format_score(number() | nil) :: String.t()
  def format_score(nil), do: "—"

  def format_score(value) when is_number(value) do
    value |> Kernel.*(1.0) |> Float.round(2) |> :erlang.float_to_binary(decimals: 2)
  end

  attr(:id, :string, required: true)
  attr(:id_prefix, :string, required: true)
  attr(:title, :string, required: true)
  attr(:subtitle, :string, required: true)
  attr(:base_path, :string, required: true)
  attr(:tabs, :list, required: true)
  attr(:active_entity, :string, required: true)
  attr(:entity_meta, :map, required: true)
  attr(:results, :list, required: true)
  attr(:srql, :map, required: true)
  attr(:limit, :integer, required: true)
  attr(:pagination_page, :integer, required: true)
  attr(:current_scope, :any, required: true)
  attr(:flash, :map, required: true)
  attr(:selected_result, :map, default: nil)
  attr(:series_rows, :list, default: [])
  attr(:series_loading, :boolean, default: false)
  attr(:series_error, :string, default: nil)
  attr(:chart_mode, :string, default: "auto")
  attr(:empty_message, :string, default: "No records matched this query and time window.")
  slot(:summary)

  def shell(assigns) do
    timezone = user_timezone(assigns.current_scope)
    explore_href = explore_link(assigns.srql.query)

    assigns =
      assigns
      |> assign(:timezone, timezone)
      |> assign(:explore_href, explore_href)

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@base_path}
      srql={@srql}
      shell={:operations}
    >
      <div id={@id} class="mx-auto flex w-full max-w-7xl flex-col gap-4 p-6">
        <header class="flex flex-wrap items-start justify-between gap-3">
          <div class="min-w-0 space-y-1">
            <div class="flex flex-wrap items-center gap-2">
              <h1 class="text-xl font-semibold tracking-tight text-sr-ink">{@title}</h1>
              <.ui_badge variant="outline" size="xs">
                {@entity_meta.label}
              </.ui_badge>
              <span
                :if={is_nil(@srql.error) && @results != []}
                class="text-xs tabular-nums text-sr-muted"
              >
                {length(@results)} {if length(@results) == 1, do: "row", else: "rows"}
              </span>
            </div>
            <p class="text-sm text-sr-muted">{@subtitle}</p>
          </div>

          <div class="flex shrink-0 items-center gap-2">
            <.link
              :if={@explore_href}
              id={"#{@id_prefix}-open-explore"}
              navigate={@explore_href}
              class="text-xs font-medium text-sr-brand hover:underline"
            >
              Open in Explorer
            </.link>
          </div>
        </header>

        <nav
          id={"#{@id_prefix}-tabs"}
          aria-label={"#{@title} entities"}
          class="flex flex-wrap items-center gap-1.5 border-b border-sr-line pb-3"
        >
          <.ui_button
            :for={tab <- @tabs}
            id={"#{@id_prefix}-tab-#{tab.id}"}
            size="xs"
            variant={if @active_entity == tab.id, do: "primary", else: "outline"}
            active={@active_entity == tab.id}
            patch={tab_href(@base_path, tab.id, @limit)}
          >
            {tab.label}
          </.ui_button>
        </nav>

        <div
          :if={@summary != [] && is_nil(@srql.error) && @results != []}
          id={"#{@id_prefix}-summary"}
        >
          {render_slot(@summary)}
        </div>

        <ResultViewer.render
          rows={@results}
          srql={@srql}
          limit={@limit}
          current_page={@pagination_page}
          timezone={@timezone}
          base_path={@base_path}
          id_prefix={@id_prefix}
          selected_result={@selected_result}
          series_rows={@series_rows}
          series_loading={@series_loading}
          series_error={@series_error}
          chart_mode={@chart_mode}
          empty_message={@empty_message}
        />
      </div>
    </Layouts.app>
    """
  end

  attr(:id, :string, required: true)
  attr(:cards, :list, required: true)

  def kpi_strip(assigns) do
    ~H"""
    <section
      id={@id}
      aria-label="Domain summary KPIs"
      class="grid grid-cols-2 gap-3 sm:grid-cols-4"
    >
      <div
        :for={{card, idx} <- Enum.with_index(@cards)}
        id={"#{@id}-card-#{idx}"}
        class="rounded-xl border border-sr-line bg-sr-surface p-3.5"
      >
        <div class="text-xs font-medium text-sr-muted">{card.label}</div>
        <div class={["mt-1 text-xl font-semibold tabular-nums", tone_text_class(Map.get(card, :tone))]}>
          {card.value}
        </div>
        <div :if={Map.get(card, :detail)} class="mt-0.5 text-[11px] text-sr-muted">
          {card.detail}
        </div>
      </div>
    </section>
    """
  end

  attr(:id, :string, required: true)
  attr(:bar_chart, :map, default: nil)
  attr(:bar_title, :string, default: "Breakdown")
  attr(:gauge_chart, :map, default: nil)
  attr(:gauge_title, :string, default: "Utilization")
  attr(:timezone, :string, required: true)

  def chart_row(assigns) do
    has_any? = not is_nil(assigns.bar_chart) or not is_nil(assigns.gauge_chart)
    assigns = assign(assigns, :has_any?, has_any?)

    ~H"""
    <div
      :if={@has_any?}
      id={@id}
      class={[
        "grid grid-cols-1 gap-3",
        @bar_chart && @gauge_chart && "lg:grid-cols-3"
      ]}
    >
      <section
        :if={@gauge_chart}
        aria-label={@gauge_title}
        class="rounded-xl border border-sr-line bg-sr-surface p-4"
      >
        <h2 class="mb-2 text-xs font-semibold uppercase tracking-wide text-sr-muted">
          {@gauge_title}
        </h2>
        <div class="h-44 min-h-44 w-full">
          <.dashboard_panel_chart
            id={"#{@id}-gauge"}
            chart={@gauge_chart}
            timezone={@timezone}
          />
        </div>
      </section>

      <section
        :if={@bar_chart}
        aria-label={@bar_title}
        class={[
          "rounded-xl border border-sr-line bg-sr-surface p-4",
          @gauge_chart && "lg:col-span-2"
        ]}
      >
        <h2 class="mb-2 text-xs font-semibold uppercase tracking-wide text-sr-muted">
          {@bar_title}
        </h2>
        <div class="h-44 min-h-44 w-full">
          <.dashboard_panel_chart
            id={"#{@id}-bar"}
            chart={@bar_chart}
            timezone={@timezone}
          />
        </div>
      </section>
    </div>
    """
  end

  defp resolve_active_entity(raw_query, allowed_entities, default_entity) do
    if is_binary(raw_query) and String.trim(raw_query) != "" do
      case SRQLPage.entity_from_query(raw_query) do
        nil ->
          default_entity

        raw ->
          canonical = Catalog.entity(String.downcase(raw)).id
          if canonical in allowed_entities, do: canonical, else: default_entity
      end
    else
      default_entity
    end
  end

  defp ensure_query_param(params, entity, limit) do
    case Map.get(params, "q") do
      q when is_binary(q) ->
        if String.trim(q) == "", do: Map.put(params, "q", default_query(entity, limit)), else: params

      _ ->
        Map.put(params, "q", default_query(entity, limit))
    end
  end

  defp maybe_fetch_series(socket, row) do
    if Phoenix.LiveView.connected?(socket) and ResultPresenter.metric_row?(socket.assigns.srql, row) do
      case ResultPresenter.build_series_query(socket.assigns.srql, row) do
        query when is_binary(query) ->
          ref = make_ref()
          scope = socket.assigns.current_scope
          mod = srql_module()

          socket
          |> assign(:series_loading, true)
          |> assign(:series_request_ref, ref)
          |> Phoenix.LiveView.start_async({:srql_result_series, ref}, fn ->
            case mod.query(query, %{limit: 200, scope: scope}) do
              {:ok, %{"results" => rows}} when is_list(rows) -> {:ok, rows}
              {:ok, _} -> {:ok, []}
              {:error, reason} -> {:error, inspect(reason)}
            end
          end)

        _ ->
          assign(socket, :series_loading, false)
      end
    else
      assign(socket, :series_loading, false)
    end
  end

  defp clear_detail_state(socket) do
    socket
    |> assign(:selected_result, nil)
    |> assign(:series_rows, [])
    |> assign(:series_loading, false)
    |> assign(:series_error, nil)
    |> assign(:chart_mode, "auto")
    |> assign(:series_request_ref, nil)
  end

  defp explore_link(query) when is_binary(query) and query != "" do
    "/explore?" <> URI.encode_query(%{"q" => query})
  end

  defp explore_link(_), do: nil

  defp maybe_append(list, true, item), do: list ++ [item]
  defp maybe_append(list, false, _item), do: list

  defp first_meaningful_string(row, keys) do
    Enum.find_value(keys, fn key -> meaningful_string(Map.get(row, key)) end)
  end

  defp meaningful_string(nil), do: nil
  defp meaningful_string(value) when is_atom(value), do: value |> Atom.to_string() |> meaningful_string()

  defp meaningful_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "" or String.downcase(trimmed) == "unknown", do: nil, else: trimmed
  end

  defp meaningful_string(value) when is_number(value), do: to_string(value)
  defp meaningful_string(_), do: nil

  defp parse_number(value) when is_number(value), do: {:ok, value}

  defp parse_number(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {num, ""} -> {:ok, num}
      _ -> :error
    end
  end

  defp parse_number(_), do: :error

  defp tone_text_class(:success), do: "text-emerald-600 dark:text-emerald-400"
  defp tone_text_class(:warning), do: "text-amber-600 dark:text-amber-400"
  defp tone_text_class(:error), do: "text-red-600 dark:text-red-400"
  defp tone_text_class(:info), do: "text-sky-600 dark:text-sky-400"
  defp tone_text_class(_), do: "text-sr-ink"

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end
end
