defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Rows do
  @moduledoc false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.EventWriter.Processors.AnomalyEpisodeRegistry

  @ocsf_vulnerability_finding_class_uid Schema.ocsf_vulnerability_finding_class_uid()

  @ocsf_detection_finding_class_uid Schema.ocsf_detection_finding_class_uid()

  @occurrence_key Schema.occurrence_key()

  @source_key Schema.source_key()

  def admission_keys,
    do: [@occurrence_key, @source_key, AnomalyEpisodeRegistry.delivered_event_id_key()]

  def alert_evaluation_event_row?(row),
    do: inventory_event_row?(row) or causal_prediction_row?(row)

  defp inventory_event_row?(%{metadata: %{"signal_type" => "inventory"}}), do: true
  defp inventory_event_row?(%{unmapped: %{"signal_type" => "inventory"}}), do: true
  defp inventory_event_row?(_row), do: false

  def ash_recorded_row?(row),
    do: inventory_vulnerability_finding_row?(row) or causal_prediction_row?(row)

  defp inventory_vulnerability_finding_row?(
         %{class_uid: @ocsf_vulnerability_finding_class_uid} = row
       ) do
    inventory_event_row?(row)
  end

  defp inventory_vulnerability_finding_row?(_row), do: false

  def inventory_vulnerability_lifecycle_row?(row) do
    inventory_vulnerability_finding_row?(row) and
      row_value(row, "event_type") == "vulnerability_assessment"
  end

  def causal_prediction_row?(%{class_uid: @ocsf_detection_finding_class_uid} = row) do
    signal_type = row_value(row, "signal_type")
    event_type = row_value(row, "event_type")

    signal_type == "prediction" and
      event_type in ["anomaly", "anomaly_detection", "capacity_forecast"]
  end

  def causal_prediction_row?(_row), do: false

  def row_value(row, key) when is_map(row) and is_binary(key) do
    metadata = Map.get(row, :metadata) || Map.get(row, "metadata") || %{}
    unmapped = Map.get(row, :unmapped) || Map.get(row, "unmapped") || %{}

    Map.get(metadata, key) || Map.get(unmapped, key)
  end
end
