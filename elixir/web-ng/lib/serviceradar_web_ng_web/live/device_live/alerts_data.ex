defmodule ServiceRadarWebNGWeb.DeviceLive.AlertsData do
  @moduledoc false

  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadarWebNGWeb.SnmpDisplay

  require Logger

  @limit 50

  def limit, do: @limit

  def load_alerts(device_uid, scope) do
    query =
      Alert
      |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
      |> Ash.Query.sort(triggered_at: :desc)
      |> Ash.Query.limit(@limit)

    case Ash.read(query, scope: scope, domain: ServiceRadar.Monitoring) do
      {:ok, alerts} ->
        {:ok, Enum.map(alerts, fn alert -> %{alert | title: SnmpDisplay.line(alert.title)} end)}

      {:error, reason} ->
        Logger.warning("Device alerts load failed for #{device_uid}: #{inspect(reason)}")
        {:error, "Failed to load alerts"}
    end
  end
end
