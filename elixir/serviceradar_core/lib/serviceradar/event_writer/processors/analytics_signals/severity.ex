defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Severity do
  @moduledoc false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Fields

  def normalize_severity(payload) do
    severity_id =
      cond do
        is_integer(payload["severity_id"]) -> clamp_severity(payload["severity_id"])
        is_integer(payload["severity"]) -> clamp_severity(payload["severity"])
        is_binary(payload["severity"]) -> severity_from_string(payload["severity"])
        true -> 3
      end

    anomaly_severity_backstop(payload, severity_id)
  end

  defp anomaly_severity_backstop(payload, severity_id) when is_map(payload) do
    severity_id
    |> maybe_cap_pending_anomaly_severity(payload)
    |> maybe_cap_edge_drift_severity(payload)
  end

  defp anomaly_severity_backstop(_payload, severity_id), do: severity_id

  def maybe_cap_pending_anomaly_severity(severity_id, payload) do
    if anomaly_pending_reason?(payload), do: min(severity_id, 2), else: severity_id
  end

  def maybe_cap_edge_drift_severity(severity_id, payload) do
    if anomaly_edge_drift?(payload), do: min(severity_id, 4), else: severity_id
  end

  defp clamp_severity(value) when value < 0, do: 0
  defp clamp_severity(value) when value > 6, do: 6
  defp clamp_severity(value), do: value

  @severity_map %{
    "unknown" => 0,
    "informational" => 1,
    "info" => 1,
    "low" => 2,
    "medium" => 3,
    "high" => 4,
    "critical" => 5,
    "fatal" => 6
  }

  defp severity_from_string(value) do
    Map.get(@severity_map, String.downcase(value), 3)
  end

  def severity_name(0), do: "Unknown"
  def severity_name(1), do: "Informational"
  def severity_name(2), do: "Low"
  def severity_name(3), do: "Medium"
  def severity_name(4), do: "High"
  def severity_name(5), do: "Critical"
  def severity_name(6), do: "Fatal"
  def severity_name(_), do: "Unknown"

  def cvss_severity_id(payload) when is_map(payload) do
    payload
    |> cvss_score()
    |> case do
      score when is_number(score) and score >= 9.0 -> 5
      score when is_number(score) and score >= 7.0 -> 4
      score when is_number(score) and score >= 4.0 -> 3
      score when is_number(score) and score > 0.0 -> 2
      score when is_number(score) -> 0
      _ -> nil
    end
  end

  def cvss_score(payload) when is_map(payload) do
    [
      payload["cvss_score"],
      payload["cvssScore"],
      payload["cvss"],
      payload["cvss_base_score"],
      payload["cvssBaseScore"],
      get_in(payload, ["vulnerability", "cvss_score"]),
      get_in(payload, ["vulnerability", "cvssScore"]),
      get_in(payload, ["advisory", "cvss_score"]),
      get_in(payload, ["advisory", "cvssScore"])
    ]
    |> Fields.first_present()
    |> Fields.normalize_float()
  end

  def anomaly_pending_reason?(payload) when is_map(payload) do
    Fields.anomaly_shaped_payload?(payload) and
      Enum.any?(
        [
          get_in(payload, ["anomaly", "reason"]),
          payload["reason"],
          payload["message"]
        ],
        fn
          value when is_binary(value) ->
            value
            |> String.trim()
            |> String.downcase()
            |> String.starts_with?("breach pending")

          _ ->
            false
        end
      )
  end

  def anomaly_pending_reason?(_payload), do: false

  defp anomaly_edge_drift?(payload) when is_map(payload) do
    Fields.anomaly_shaped_payload?(payload) and
      (payload["verdict_source"] == "edge-drift" or
         get_in(payload, ["anomaly", "verdict_source"]) == "edge-drift" or
         payload["detector_method"] == "cusum_drift" or
         get_in(payload, ["anomaly", "detector_method"]) == "cusum_drift")
  end

  defp anomaly_edge_drift?(_payload), do: false
end
