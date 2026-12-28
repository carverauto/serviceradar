defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Evaluation do
  @moduledoc false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Rows
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.Observability.AnomalyDispositionReporter

  require Logger

  @ocsf_detection_finding_class_uid Schema.ocsf_detection_finding_class_uid()
  def alert_evaluation_rows(ocsf_rows) when is_list(ocsf_rows) do
    ocsf_rows
    |> Enum.filter(&Rows.alert_evaluation_event_row?/1)
    |> Enum.map(&alert_evaluation_row/1)
  end

  def alert_evaluation_row(%{id: <<_::128>> = id} = row) do
    case_result =
      case Ecto.UUID.load(id) do
        {:ok, uuid} -> %{row | id: uuid}
        :error -> row
      end

    canonicalize_alert_evaluation_row(case_result)
  end

  def alert_evaluation_row(%{id: id} = row) when is_binary(id) do
    case_result =
      case Ecto.UUID.cast(id) do
        {:ok, uuid} -> %{row | id: uuid}
        :error -> row
      end

    canonicalize_alert_evaluation_row(case_result)
  end

  def alert_evaluation_row(row), do: canonicalize_alert_evaluation_row(row)

  defp canonicalize_alert_evaluation_row(
         %{class_uid: @ocsf_detection_finding_class_uid, unmapped: unmapped} = row
       )
       when is_map(unmapped) do
    case {Rows.row_value(row, "signal_type"), Rows.row_value(row, "event_type")} do
      {"prediction", event_type} when event_type in ["anomaly", "anomaly_detection"] ->
        %{
          row
          | unmapped:
              Map.merge(unmapped, %{"signal_type" => "prediction", "event_type" => event_type})
        }

      {"prediction", "capacity_forecast"} ->
        %{
          row
          | unmapped:
              Map.merge(unmapped, %{
                "signal_type" => "prediction",
                "event_type" => "capacity_forecast"
              })
        }

      _ ->
        row
    end
  end

  defp canonicalize_alert_evaluation_row(row), do: row

  # Out-of-band, report-only anomaly disposition (OpenSpec 1.11). After the class-2004
  # anomaly findings are persisted, fire-and-forget each to AnomalyDispositionReporter,
  # which drives AnomalyDisposition.report_finding/2 OFF the stateful-alert hot path.
  # Telemetry-only: it never mutates an alert and never blocks ingest. Wrapped so a
  # mapping defect can never fail the batch insert.
  def report_anomaly_dispositions(rows) when is_list(rows) do
    Enum.each(rows, fn row ->
      with true <- anomaly_disposition_row?(row),
           %{} = finding <- anomaly_disposition_finding(row) do
        AnomalyDispositionReporter.report(finding)
      else
        _ -> :ok
      end
    end)

    :ok
  rescue
    error ->
      Logger.warning("anomaly disposition dispatch failed: #{inspect(error)}")
      :ok
  end

  # class-2004 anomaly findings only (NOT capacity_forecast, which carries no spike peak
  # and would only ever `:ignore` in the disposition).
  defp anomaly_disposition_row?(%{class_uid: @ocsf_detection_finding_class_uid} = row) do
    Rows.row_value(row, "signal_type") == "prediction" and
      Rows.row_value(row, "event_type") in ["anomaly", "anomaly_detection"]
  end

  defp anomaly_disposition_row?(_row), do: false

  def anomaly_disposition_finding(row) do
    metadata = Map.get(row, :metadata) || Map.get(row, "metadata") || %{}
    service_radar = Map.get(metadata, "service_radar") || %{}
    dimensions = get_in(metadata, ["finding_info", "dimensions"]) || %{}

    device_id = service_radar["device_id"]
    peak_value = dimensions["episode_peak_value"]
    peak_at = dimensions["episode_peak_at_unix_nano"]

    if is_binary(device_id) and not is_nil(peak_value) and not is_nil(peak_at) do
      source_identity =
        %{
          "device_id" => device_id,
          "metric_class" => service_radar["metric_class"],
          "metric_name" => service_radar["metric_name"],
          "if_index" => service_radar["if_index"],
          "target_device_ip" => dimensions["target_device_ip"]
        }
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new()

      %{
        source_identity: source_identity,
        episode_peak_value: peak_value,
        episode_peak_at_unix_nano: peak_at
      }
    end
  end
end
