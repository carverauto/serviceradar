defmodule ServiceRadarWebNGWeb.Api.MobileAlertController do
  @moduledoc """
  Alert actions for the iOS and Android apps.

  They go through `AlertActions`, as the alert page of the web does, so the same
  permission is checked against the user's current role and the same audit row is
  written. An alert whose state no longer allows the action is not an error: the
  answer carries the alert as it is now, and the app says who was first.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.AlertActions
  alias ServiceRadarWebNGWeb.Api.MobileAlertJSON
  alias ServiceRadarWebNGWeb.Api.MobileErrors

  require Logger

  @opts [source: :api]

  @doc "POST /api/mobile/v1/alerts/:id/acknowledge"
  def acknowledge(conn, %{"id" => id}) do
    answer(conn, :acknowledge, id, AlertActions.acknowledge(conn.assigns.current_scope, id, @opts))
  end

  @doc "POST /api/mobile/v1/alerts/:id/snooze"
  def snooze(conn, %{"id" => id} = params) do
    # Without `custom_minutes`, so only the enumerated durations are accepted.
    case AlertActions.snooze_seconds(Map.take(params, ["duration"])) do
      {:ok, seconds} ->
        answer(conn, :snooze, id, AlertActions.snooze(conn.assigns.current_scope, id, seconds, @opts))

      :error ->
        durations = Enum.map_join(AlertActions.snooze_options(), ", ", & &1.value)
        MobileErrors.invalid(conn, "duration must be one of #{durations}")
    end
  end

  @doc "POST /api/mobile/v1/alerts/:id/unsnooze"
  def unsnooze(conn, %{"id" => id}) do
    answer(conn, :unsnooze, id, AlertActions.unsnooze(conn.assigns.current_scope, id, @opts))
  end

  @doc "POST /api/mobile/v1/alerts/:id/resolve"
  def resolve(conn, %{"id" => id}) do
    answer(conn, :resolve, id, AlertActions.resolve(conn.assigns.current_scope, id, @opts))
  end

  defp answer(conn, action, id, result) do
    case result do
      {:ok, alert} ->
        json(conn, MobileAlertJSON.change(true, alert))

      {:error, :not_authorized} ->
        MobileErrors.forbidden(conn, "You do not have permission to change alerts")

      {:error, :not_found} ->
        MobileErrors.not_found(conn)

      {:error, :unavailable} ->
        MobileErrors.unavailable(conn)

      {:error, {:not_allowed, _reason}} ->
        not_applied(conn, action, id)

      {:error, {:engine, reason}} ->
        Logger.warning("Mobile alert action #{action} failed: #{inspect(reason)}")
        not_applied(conn, action, id)
    end
  end

  # Someone else may have changed the alert between the check and the write.
  defp not_applied(conn, action, id) do
    with {:ok, alert} <- AlertActions.load(conn.assigns.current_scope, id),
         %{^action => %{enabled?: false}} <- AlertActions.action_states(alert) do
      json(conn, MobileAlertJSON.change(false, alert))
    else
      {:error, :not_found} -> MobileErrors.not_found(conn)
      _unavailable_or_enabled -> MobileErrors.unavailable(conn)
    end
  end
end
