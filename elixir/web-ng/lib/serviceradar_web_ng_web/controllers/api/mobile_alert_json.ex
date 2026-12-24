defmodule ServiceRadarWebNGWeb.Api.MobileAlertJSON do
  @moduledoc "The answer to an alert action, with the alert under the names of an SRQL `in:alerts` row."

  alias ServiceRadar.Monitoring.Alert

  @fields ~w(
    id title description severity status source_type device_uid agent_uid
    metric_name metric_value threshold_value comparison triggered_at
    acknowledged_at acknowledged_by resolved_at resolved_by resolution_note
    escalated_at escalation_reason snooze_until
  )a

  @doc "`applied?` is false when the alert was already past the action, for example acknowledged by someone else."
  @spec change(boolean(), Alert.t()) :: map()
  def change(applied?, %Alert{} = alert), do: %{applied: applied?, alert: Map.take(alert, @fields)}
end
