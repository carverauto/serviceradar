defmodule ServiceRadarWebNGWeb.MobileAlertContract do
  @moduledoc "The alert action answers of `MobileContract`, about the first alert of `query_alerts.json`."

  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadarWebNGWeb.Api.MobileAlertJSON

  @alert %Alert{
    id: "00000000-0000-4000-8000-0000000000e1",
    title: "CPU usage is high on host01.example.com",
    description: "CPU usage was above 90 % for 5 minutes",
    severity: :critical,
    status: :escalated,
    source_type: :device,
    device_uid: "sr:00000000-0000-4000-8000-0000000000d1",
    agent_uid: "agent-site01",
    metric_name: "cpu.usage_percent",
    metric_value: 97.5,
    threshold_value: 90.0,
    comparison: :greater_than,
    triggered_at: ~U[2026-06-12 11:40:00Z],
    escalated_at: ~U[2026-06-12 11:50:00Z],
    escalation_reason: "Not acknowledged for 10 minutes"
  }

  def document("alert_acknowledged.json"), do: MobileAlertJSON.change(true, acknowledged("operator@example.com"))

  def document("alert_already_acknowledged.json"),
    do: MobileAlertJSON.change(false, acknowledged("other.operator@example.com"))

  # A snooze leaves the status as it was.
  def document("alert_snoozed.json"),
    do: MobileAlertJSON.change(true, %{@alert | snooze_until: ~U[2026-06-12 13:00:00.000000Z]})

  defp acknowledged(by) do
    %{@alert | status: :acknowledged, acknowledged_at: ~U[2026-06-12 12:00:00Z], acknowledged_by: by}
  end
end
