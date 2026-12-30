defmodule ServiceRadarWebNGWeb.DashboardLive.Index.QueryResults do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.DashboardLive.Index.QueryResultModal
  alias ServiceRadarWebNGWeb.DashboardLive.Index.QueryResultPresenter

  attr(:rows, :list, required: true)
  attr(:srql, :map, required: true)
  attr(:limit, :integer, required: true)
  attr(:current_page, :integer, required: true)
  attr(:timezone, :string, required: true)
  attr(:selected_result, :map, default: nil)
  attr(:series_rows, :list, default: [])
  attr(:series_loading, :boolean, default: false)
  attr(:series_error, :string, default: nil)
  attr(:chart_mode, :string, default: "auto")

  def render(assigns) do
    metric? = QueryResultPresenter.metric_rows?(assigns.srql, assigns.rows)
    entity = QueryResultPresenter.entity(assigns.srql)

    assigns =
      assigns
      |> assign(:metric?, metric?)
      |> assign(:entity, entity)
      |> assign_table_data(metric?)

    ~H"""
    <section id="dashboard-query-results" class="space-y-4">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="flex flex-wrap items-center gap-2">
          <h1 class="text-lg font-semibold text-sr-ink">Query results</h1>
          <.ui_badge :if={@entity} variant="outline" size="xs">
            {@entity}
          </.ui_badge>
          <span :if={is_nil(@srql.error) && @rows != []} class="text-xs text-sr-muted tabular-nums">
            {length(@rows)} {if length(@rows) == 1, do: "row", else: "rows"}
          </span>
        </div>
        <.link navigate={~p"/dashboard"} class="text-sm text-sr-brand hover:underline">
          Operations dashboard
        </.link>
      </div>

      <p
        :if={@srql.error}
        id="dashboard-query-error"
        role="alert"
        class="text-sm text-red-700 dark:text-red-300"
      >
        {@srql.error}
      </p>

      <.metric_summary_panel
        :if={is_nil(@srql.error) && @metric? && @summary_cards != []}
        cards={@summary_cards}
        timezone={@timezone}
      />

      <.metric_table
        :if={is_nil(@srql.error) && @metric?}
        table={@table}
        timezone={@timezone}
      />

      <.generic_table
        :if={is_nil(@srql.error) && !@metric?}
        table={@table}
        timezone={@timezone}
      />

      <.ui_pagination
        :if={is_nil(@srql.error)}
        prev_cursor={Map.get(@srql.pagination, "prev_cursor")}
        next_cursor={Map.get(@srql.pagination, "next_cursor")}
        base_path="/dashboard"
        query={@srql.query}
        limit={@limit}
        result_count={length(@rows)}
        current_page={@current_page}
      />

      <QueryResultModal.render
        :if={@selected_result}
        selected={@selected_result}
        srql={@srql}
        all_rows={@rows}
        series_rows={@series_rows}
        series_loading={@series_loading}
        series_error={@series_error}
        chart_mode={@chart_mode}
        timezone={@timezone}
      />
    </section>
    """
  end

  defp assign_table_data(assigns, true) do
    assigns
    |> assign(:table, QueryResultPresenter.build_metric_table(assigns.rows))
    |> assign(:summary_cards, QueryResultPresenter.build_metric_summary_cards(assigns.rows))
  end

  defp assign_table_data(assigns, false) do
    assigns
    |> assign(:table, QueryResultPresenter.build_generic_table(assigns.srql, assigns.rows))
    |> assign(:summary_cards, [])
  end

  attr(:cards, :list, required: true)
  attr(:timezone, :string, required: true)

  defp metric_summary_panel(assigns) do
    ~H"""
    <section
      id="dashboard-query-summary-panel"
      aria-label="Metric summary visualizations"
      class="grid grid-cols-1 gap-3 md:grid-cols-2 xl:grid-cols-3"
    >
      <div
        :for={card <- @cards}
        id={card.dom_id}
        role="button"
        tabindex="0"
        phx-click="open_query_result_detail"
        phx-value-index={card.index}
        phx-keydown="open_query_result_detail"
        phx-key="Enter"
        class="group flex cursor-pointer flex-col gap-2 rounded-xl border border-sr-line bg-sr-surface p-3 text-left transition-colors hover:border-sr-brand/50 hover:bg-sr-subtle/30 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-sr-focus"
      >
        <div class="flex items-start justify-between gap-2">
          <div class="min-w-0">
            <div class="flex flex-wrap items-center gap-1.5">
              <span
                class="truncate font-mono text-xs font-medium text-sr-ink group-hover:text-sr-brand"
                title={card.metric_name}
              >
                {card.metric_name}
              </span>
              <.ui_badge :if={card.metric_type} variant="outline" size="xs">
                {card.metric_type}
              </.ui_badge>
            </div>
            <div class="mt-1 flex flex-wrap items-center gap-1.5 text-[11px] text-sr-muted">
              <.ui_badge :if={card.collector_target?} variant="info" size="xs">
                {card.target_label}
              </.ui_badge>
              <span
                :if={!card.collector_target? && card.target_label}
                class="max-w-[11rem] truncate font-mono"
                title={card.target_label}
              >
                {card.target_label}
              </span>
              <.ui_badge :if={card.scope_chip} variant="ghost" size="xs">
                {card.scope_chip}
              </.ui_badge>
            </div>
          </div>

          <div class="shrink-0 text-right">
            <div class="font-mono text-sm font-semibold tabular-nums text-sr-ink">
              {card.formatted_latest}
            </div>
            <div class="text-[10px] text-sr-muted tabular-nums">
              {card.sample_count} {if card.sample_count == 1, do: "sample", else: "samples"}
            </div>
          </div>
        </div>

        <div class="h-36 min-h-36 w-full">
          <.dashboard_panel_chart
            id={card.chart_id}
            chart={card.chart}
            timezone={@timezone}
          />
        </div>
      </div>
    </section>
    """
  end

  attr(:table, :map, required: true)
  attr(:timezone, :string, required: true)

  defp metric_table(assigns) do
    ~H"""
    <div
      tabindex="0"
      role="region"
      aria-label="Metric query results"
      class="overflow-x-auto rounded-xl border border-sr-line bg-sr-surface"
    >
      <table
        id="dashboard-query-table"
        class={ui_table_class(size: "sm", zebra: true, class: "w-full")}
      >
        <thead class="sticky top-0 z-10 bg-sr-surface">
          <tr>
            <th
              :for={col <- @table.columns}
              class={[
                "whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60",
                col == :value && "text-right"
              ]}
            >
              {metric_column_label(col)}
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@table.rows == []}>
            <td
              colspan={max(length(@table.columns), 1)}
              class="py-8 text-center text-sm text-sr-muted"
            >
              No results for this query and time window.
            </td>
          </tr>

          <tr
            :for={row <- @table.rows}
            id={"dashboard-query-table-row-#{row.index}"}
            class="group cursor-pointer transition-colors hover:bg-sr-subtle/50"
          >
            <td
              :for={col <- @table.columns}
              class={metric_cell_class(col)}
              phx-click={if col != :target || !row.device_link?, do: "open_query_result_detail"}
              phx-value-index={row.index}
            >
              <.metric_cell col={col} row={row} timezone={@timezone} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr(:col, :atom, required: true)
  attr(:row, :map, required: true)
  attr(:timezone, :string, required: true)

  defp metric_cell(%{col: :timestamp} = assigns) do
    ~H"""
    <.user_time
      :if={@row.timestamp}
      id={"dashboard-query-table-time-#{@row.index}"}
      value={@row.timestamp}
      timezone={@timezone}
      style={:compact}
      class="font-mono text-[11px] text-sr-muted"
    />
    <span :if={is_nil(@row.timestamp)} class="text-xs text-sr-muted">—</span>
    """
  end

  defp metric_cell(%{col: :metric} = assigns) do
    ~H"""
    <div class="flex min-w-0 flex-wrap items-center gap-1.5">
      <button
        id={"dashboard-query-open-#{@row.index}"}
        type="button"
        phx-click="open_query_result_detail"
        phx-value-index={@row.index}
        class="max-w-full truncate text-left font-mono text-xs font-medium text-sr-ink hover:text-sr-brand hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-sr-focus rounded"
        title={@row.metric_name}
      >
        {@row.metric_name}
      </button>
      <.ui_badge :if={@row.metric_type} variant="outline" size="xs">
        {@row.metric_type}
      </.ui_badge>
      <.ui_badge :if={@row.kind} variant="info" size="xs">
        {@row.kind}
      </.ui_badge>
    </div>
    """
  end

  defp metric_cell(%{col: :value} = assigns) do
    ~H"""
    <span class="font-mono text-xs font-semibold tabular-nums text-sr-ink">
      {@row.formatted_value}
    </span>
    """
  end

  defp metric_cell(%{col: :target} = assigns) do
    ~H"""
    <div class="flex min-w-0 flex-wrap items-center gap-1.5 text-xs">
      <.link
        :if={@row.device_link?}
        navigate={~p"/devices/#{@row.device_id}"}
        class="max-w-[14rem] truncate font-mono text-[11px] text-sr-brand hover:underline"
        title={@row.device_id}
      >
        {@row.device_id}
      </.link>
      <.ui_badge :if={!@row.device_link? && @row.collector_target?} variant="info" size="xs">
        {@row.collector_label}
      </.ui_badge>
      <.ui_badge
        :if={!@row.device_link? && @row.collector_target? && @row.collector_site}
        variant="outline"
        size="xs"
      >
        {@row.collector_site}
      </.ui_badge>
      <span
        :if={!@row.device_link? && !@row.collector_target? && @row.target_label}
        class="max-w-[14rem] truncate font-mono text-[11px] text-sr-ink"
        title={@row.target_label}
      >
        {@row.target_label}
      </span>
      <.ui_badge :if={@row.worker_label} variant="ghost" size="xs">
        {@row.worker_label}
      </.ui_badge>
      <.ui_badge :if={@row.interface_label} variant="ghost" size="xs">
        {@row.interface_label}
      </.ui_badge>
    </div>
    """
  end

  defp metric_cell(%{col: :context} = assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-1">
      <.ui_badge
        :for={chip <- @row.context_chips}
        variant="ghost"
        size="xs"
        class="max-w-[14rem] truncate"
        title={chip}
      >
        {chip}
      </.ui_badge>
    </div>
    """
  end

  attr(:table, :map, required: true)
  attr(:timezone, :string, required: true)

  defp generic_table(assigns) do
    ~H"""
    <div
      tabindex="0"
      role="region"
      aria-label="Query results"
      class="overflow-x-auto rounded-xl border border-sr-line bg-sr-surface"
    >
      <table
        id="dashboard-query-table"
        class={ui_table_class(size: "sm", zebra: true, class: "w-full")}
      >
        <thead class="sticky top-0 z-10 bg-sr-surface">
          <tr>
            <th
              :for={col <- @table.columns}
              class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60"
            >
              {col}
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@table.rows == []}>
            <td
              colspan={max(length(@table.columns), 1)}
              class="py-8 text-center text-sm text-sr-muted"
            >
              No results for this query and time window.
            </td>
          </tr>

          <tr
            :for={row <- @table.rows}
            id={"dashboard-query-table-row-#{row.index}"}
            class="cursor-pointer transition-colors hover:bg-sr-subtle/50"
          >
            <td
              :for={{col, col_idx} <- Enum.with_index(@table.columns)}
              class="max-w-[20rem] truncate text-xs"
              phx-click={generic_cell_click(Map.get(row.cells, col))}
              phx-value-index={row.index}
            >
              <.generic_cell
                id={"dashboard-query-table-cell-#{row.index}-#{col_idx}"}
                cell={Map.get(row.cells, col, {:empty})}
                row_index={row.index}
                first_col?={col_idx == 0}
                timezone={@timezone}
              />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:cell, :any, required: true)
  attr(:row_index, :integer, required: true)
  attr(:first_col?, :boolean, default: false)
  attr(:timezone, :string, required: true)

  defp generic_cell(%{cell: {:empty}} = assigns) do
    ~H"""
    <span class="text-sr-muted">—</span>
    """
  end

  defp generic_cell(%{cell: {:time, value}} = assigns) do
    assigns = assign(assigns, :value, value)

    ~H"""
    <button
      :if={@first_col?}
      id={"dashboard-query-open-#{@row_index}"}
      type="button"
      phx-click="open_query_result_detail"
      phx-value-index={@row_index}
      class="text-left hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-sr-focus rounded"
    >
      <.user_time
        id={@id}
        value={@value}
        timezone={@timezone}
        style={:full}
        class="font-mono text-[11px]"
      />
    </button>
    <.user_time
      :if={!@first_col?}
      id={@id}
      value={@value}
      timezone={@timezone}
      style={:full}
      class="font-mono text-[11px]"
    />
    """
  end

  defp generic_cell(%{cell: {:device_link, device_id}} = assigns) do
    assigns = assign(assigns, :device_id, device_id)

    ~H"""
    <.link
      navigate={~p"/devices/#{@device_id}"}
      class="font-mono text-[11px] text-sr-brand hover:underline"
    >
      {@device_id}
    </.link>
    """
  end

  defp generic_cell(%{cell: {:boolean, value}} = assigns) do
    assigns = assign(assigns, :value, value)

    ~H"""
    <.ui_badge variant={if @value, do: "success", else: "error"} size="xs">
      {if @value, do: "Yes", else: "No"}
    </.ui_badge>
    """
  end

  defp generic_cell(%{cell: {:badge, label, variant}} = assigns) do
    assigns = assigns |> assign(:label, label) |> assign(:variant, variant)

    ~H"""
    <.ui_badge variant={@variant} size="xs">{@label}</.ui_badge>
    """
  end

  defp generic_cell(%{cell: {:chips, chips, extra}} = assigns) do
    assigns = assigns |> assign(:chips, chips) |> assign(:extra, extra)

    ~H"""
    <div class="flex flex-wrap items-center gap-1">
      <.ui_badge
        :for={chip <- @chips}
        variant="ghost"
        size="xs"
        class="max-w-[12rem] truncate"
        title={chip}
      >
        {chip}
      </.ui_badge>
      <span :if={@extra > 0} class="text-[11px] text-sr-muted">+{@extra}</span>
    </div>
    """
  end

  defp generic_cell(%{cell: {:text, text}} = assigns) do
    assigns = assign(assigns, :text, text)

    ~H"""
    <button
      :if={@first_col?}
      id={"dashboard-query-open-#{@row_index}"}
      type="button"
      phx-click="open_query_result_detail"
      phx-value-index={@row_index}
      class="max-w-full truncate text-left text-sr-ink hover:text-sr-brand hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-sr-focus rounded"
      title={@text}
    >
      {@text}
    </button>
    <span :if={!@first_col?} title={@text}>{@text}</span>
    """
  end

  defp generic_cell_click({:device_link, _}), do: nil
  defp generic_cell_click(_), do: "open_query_result_detail"

  defp metric_column_label(:timestamp), do: "Timestamp"
  defp metric_column_label(:metric), do: "Metric"
  defp metric_column_label(:value), do: "Value"
  defp metric_column_label(:target), do: "Target / Device"
  defp metric_column_label(:context), do: "Context"

  defp metric_cell_class(:timestamp), do: "whitespace-nowrap align-middle"
  defp metric_cell_class(:metric), do: "min-w-0 max-w-[22rem] align-middle"
  defp metric_cell_class(:value), do: "whitespace-nowrap text-right align-middle"
  defp metric_cell_class(:target), do: "min-w-0 max-w-[18rem] align-middle"
  defp metric_cell_class(:context), do: "min-w-0 align-middle"
end
