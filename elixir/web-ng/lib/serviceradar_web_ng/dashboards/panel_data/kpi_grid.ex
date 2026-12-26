defmodule ServiceRadarWebNG.Dashboards.PanelData.KpiGrid do
  @moduledoc "Computes KPI tiles for a `kpi_grid` panel."

  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Stat
  alias ServiceRadarWebNG.Dashboards.PanelData.Thresholds
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @type item :: %{
          label: String.t(),
          value: number() | nil,
          text: String.t(),
          unit: String.t() | nil,
          severity: String.t() | nil,
          caption: String.t() | nil
        }

  @spec build(map(), [map()], [map()]) :: %{items: [item()]}
  def build(panel, rows, _fields) do
    configured = (Map.get(panel, :display_config) || %{})["kpi_items"] || []

    items =
      for %{} = item <- configured, field = item["field"] || item[:field], is_binary(field) and field != "" do
        aggregate = item["aggregate"] || item[:aggregate] || "sum"
        values = Enum.map(rows, &Values.numeric(Map.get(&1, field)))
        value = Stat.combine(values, aggregate)
        text = if is_nil(value), do: Values.label(nil), else: Values.format(value)

        %{
          label: item["label"] || item[:label] || Fields.humanize(field),
          value: value,
          text: text,
          unit: blank_to_nil(item["unit"] || item[:unit]),
          severity: Thresholds.severity(value, item["thresholds"] || item[:thresholds]),
          caption: blank_to_nil(item["caption"] || item[:caption])
        }
      end

    %{items: items}
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: to_string(value)
end
