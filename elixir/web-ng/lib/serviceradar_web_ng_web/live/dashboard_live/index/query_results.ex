defmodule ServiceRadarWebNGWeb.DashboardLive.Index.QueryResults do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.SRQLComponents, only: [srql_results_table: 1]

  attr(:rows, :list, required: true)
  attr(:srql, :map, required: true)
  attr(:limit, :integer, required: true)
  attr(:current_page, :integer, required: true)
  attr(:timezone, :string, required: true)

  def render(assigns) do
    assigns = assign(assigns, :columns, table_columns(assigns.srql, assigns.rows))

    ~H"""
    <section id="dashboard-query-results" class="space-y-4">
      <div class="flex items-center justify-between">
        <h1 class="text-lg font-semibold">Query results</h1>
        <.link navigate={~p"/dashboard"} class="text-sm text-sr-brand">Operations dashboard</.link>
      </div>
      <p
        :if={@srql.error}
        id="dashboard-query-error"
        role="alert"
        class="text-sm text-red-700 dark:text-red-300"
      >
        {@srql.error}
      </p>
      <.srql_results_table
        :if={is_nil(@srql.error)}
        id="dashboard-query-table"
        rows={@rows}
        columns={@columns}
        timezone={@timezone}
        empty_message="No results for this query and time window."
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
    </section>
    """
  end

  defp table_columns(srql, rows) when is_list(rows) do
    row_keys =
      rows
      |> Enum.flat_map(fn
        %{} = row -> Enum.map(Map.keys(row), &to_string/1)
        _ -> []
      end)
      |> MapSet.new()

    with false <- MapSet.size(row_keys) == 0,
         columns when is_list(columns) <- viz_columns(srql),
         true <- MapSet.subset?(row_keys, MapSet.new(columns)) do
      Enum.filter(columns, &MapSet.member?(row_keys, &1))
    else
      _ -> nil
    end
  end

  defp table_columns(_srql, _rows), do: nil

  defp viz_columns(%{viz: %{"columns" => cols}}) when is_list(cols), do: normalize_viz_columns(cols)

  defp viz_columns(%{"viz" => %{"columns" => cols}}) when is_list(cols),
    do: normalize_viz_columns(cols)

  defp viz_columns(_), do: nil

  defp normalize_viz_columns(columns) when is_list(columns) do
    columns =
      columns
      |> Enum.map(&column_name/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if columns == [], do: nil, else: columns
  end

  defp column_name(%{"name" => value}) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp column_name(_), do: nil
end
