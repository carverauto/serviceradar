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
    columns = viz_columns(assigns.srql)
    max_columns = if is_list(columns), do: max(length(columns), 10), else: 10

    assigns =
      assigns
      |> assign(:columns, columns)
      |> assign(:max_columns, max_columns)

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
        max_columns={@max_columns}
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

  defp viz_columns(srql) when is_map(srql) do
    viz = Map.get(srql, :viz) || Map.get(srql, "viz")

    columns =
      case viz do
        %{"columns" => cols} when is_list(cols) -> cols
        %{columns: cols} when is_list(cols) -> cols
        _ -> nil
      end

    normalize_viz_columns(columns)
  end

  defp viz_columns(_), do: nil

  defp normalize_viz_columns(columns) when is_list(columns) do
    columns =
      columns
      |> Enum.map(&column_name/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if columns == [], do: nil, else: columns
  end

  defp normalize_viz_columns(_), do: nil

  defp column_name(%{} = column) do
    [:name, "name", :field, "field", :id, "id"]
    |> Enum.find_value(&Map.get(column, &1))
    |> column_name()
  end

  defp column_name(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp column_name(value) when is_atom(value) and not is_nil(value) do
    value |> Atom.to_string() |> column_name()
  end

  defp column_name(_), do: nil
end
