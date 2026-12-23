defmodule ServiceRadarWebNG.Dashboards.PanelData.StatusList do
  @moduledoc "The name and state of each row in a status list panel."

  alias ServiceRadarWebNG.Dashboards.PanelData.Chart
  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Table
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @type item :: %{label: String.t(), tone: atom(), status_text: String.t(), detail: String.t() | nil}

  @spec build(map(), [map()], [map()]) :: %{items: [item()], truncated?: boolean()}
  def build(panel, rows, fields) do
    status = Fields.bound(panel, ["status_field"]) || Fields.status(fields) || Fields.availability(fields)

    label =
      Fields.bound(panel, ["label_field"]) ||
        fields |> Enum.reject(&(Fields.name(&1) == status)) |> Fields.first_of_type(:string) || status

    detail = Fields.bound(panel, ["value_field"])
    detail = if detail not in [status, label], do: detail
    {rows, truncated?} = Table.shown(rows)

    %{items: Enum.map(rows, &item(&1, label, status, detail)), truncated?: truncated?}
  end

  defp item(row, label, status, detail) do
    detail = Map.get(row, detail)

    %{
      label: Values.label(Map.get(row, label)),
      tone: Values.status_tone(Map.get(row, status)),
      status_text: Chart.category(Map.get(row, status), status),
      detail: if(detail not in [nil, ""], do: Values.label(detail))
    }
  end
end
