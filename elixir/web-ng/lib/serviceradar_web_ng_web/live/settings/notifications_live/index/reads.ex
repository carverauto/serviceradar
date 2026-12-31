defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Reads do
  @moduledoc false

  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadar.Notifications.NotificationRoute
  alias ServiceRadar.Notifications.NotificationSilence

  require Ash.Query

  def recent_alerts(scope, limit) do
    Alert
    |> Ash.Query.for_read(:active)
    |> Ash.Query.sort(created_at: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, alerts} -> alerts
      {:error, _reason} -> []
    end
  end

  def fetch_channel(scope, id) do
    NotificationChannel
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.load([:provider])
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> first_or_nil()
  end

  def fetch_route(scope, id) do
    NotificationRoute
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> first_or_nil()
  end

  def fetch_silence(scope, id) do
    NotificationSilence
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> first_or_nil()
  end

  def fetch_provider(scope, id) do
    NotificationProvider
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> first_or_nil()
  end

  def first_or_nil({:ok, records}), do: List.first(records)
  def first_or_nil(_other), do: nil
end
