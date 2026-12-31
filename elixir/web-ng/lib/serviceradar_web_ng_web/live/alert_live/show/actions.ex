defmodule ServiceRadarWebNGWeb.AlertLive.Show.Actions do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadarWebNG.AlertActions
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.AlertLive.Show.Presentation

  # Runs `fun` only for a caller that currently holds the manage permission,
  # then re-reads the alert so the rendered state is the state the engine
  # returned. No optimistic update is applied anywhere on this page.
  def with_authorized_alert(socket, fun) when is_function(fun, 2) do
    alert_id = socket.assigns[:alert_id]

    cond do
      not authorized_to_manage?(socket) ->
        {:noreply, put_flash(socket, :error, AlertActions.describe_error(:not_authorized))}

      not is_binary(alert_id) or alert_id == "" ->
        {:noreply, put_flash(socket, :error, AlertActions.describe_error(:not_found))}

      true ->
        case fun.(socket.assigns.current_scope, alert_id) do
          {:ok, _alert} ->
            {:noreply,
             socket
             |> put_flash(:info, "Alert updated")
             |> load_lifecycle_state(alert_id)}

          {:error, reason} ->
            {:noreply,
             socket
             |> put_flash(:error, AlertActions.describe_error(reason))
             |> load_lifecycle_state(alert_id)}
        end
    end
  end

  def authorized_to_manage?(socket) do
    RBAC.can?(socket.assigns[:current_scope], AlertActions.permission())
  end

  # Enumerated durations only; never `String.to_atom/1` on the submitted value.
  def whitelisted_duration(value) when is_binary(value) do
    known = Enum.map(AlertActions.snooze_options(), & &1.value) ++ [AlertActions.custom_snooze_value()]

    if value in known, do: value, else: AlertActions.default_snooze_value()
  end

  def whitelisted_duration(_value), do: AlertActions.default_snooze_value()

  def custom_minutes_value(value) when is_binary(value), do: String.slice(String.trim(value), 0, 8)
  def custom_minutes_value(_value), do: ""

  # Loads the authoritative lifecycle state (and the alert's notification
  # history) from the engine. Deliberately skipped on the disconnected render:
  # the LiveView Iron Laws forbid a database query in a disconnected mount, and
  # the static HTML is replaced as soon as the socket connects.
  def load_lifecycle_state(socket, alert_id) do
    if connected?(socket) and is_binary(alert_id) and alert_id != "" do
      scope = socket.assigns[:current_scope]

      record =
        case AlertActions.load(scope, alert_id) do
          {:ok, alert} -> alert
          {:error, _reason} -> nil
        end

      socket
      |> assign(:alert_record, record)
      |> assign(:action_states, AlertActions.action_states(record))
      |> assign(:alert_snoozed?, AlertActions.snoozed?(record))
      |> load_deliveries(alert_id)
    else
      socket
    end
  end

  defp load_deliveries(socket, alert_id) do
    if socket.assigns[:can_view_deliveries?] do
      case AlertActions.deliveries(socket.assigns[:current_scope], alert_id) do
        {:ok, deliveries} ->
          socket
          |> assign(:deliveries, deliveries)
          |> assign(:delivery_counts, AlertActions.delivery_counts(deliveries))
          |> assign(:deliveries_error, nil)

        {:error, _reason} ->
          socket
          |> assign(:deliveries, [])
          |> assign(:delivery_counts, AlertActions.delivery_counts([]))
          |> assign(:deliveries_error, "Notification history is unavailable.")
      end
    else
      socket
    end
  end

  def load_alert(result, alert_id, scope) do
    case result do
      {:ok, %{"results" => [alert | _]}} when is_map(alert) ->
        {alert, nil}

      {:ok, %{"results" => []}} ->
        fallback_load_alert(alert_id, scope, "Alert not found.")

      {:ok, _} ->
        fallback_load_alert(alert_id, scope, "Unexpected response format")

      {:error, reason} ->
        fallback_load_alert(alert_id, scope, "Failed to load alert: #{Presentation.format_error(reason)}")
    end
  end

  defp fallback_load_alert(alert_id, scope, fallback_error) do
    case AlertActions.load(scope, alert_id) do
      {:ok, %Alert{} = alert_record} ->
        {alert_record_to_map(alert_record), nil}

      _ ->
        {nil, fallback_error}
    end
  end

  defp alert_record_to_map(%Alert{} = record) do
    %{
      "id" => value_to_string(record.id),
      "title" => record.title,
      "description" => record.description,
      "severity" => value_to_string(record.severity),
      "status" => value_to_string(record.status),
      "source_type" => value_to_string(record.source_type),
      "source_id" => record.source_id,
      "service_check_id" => value_to_string(record.service_check_id),
      "device_uid" => record.device_uid,
      "agent_uid" => record.agent_uid,
      "event_id" => value_to_string(record.event_id),
      "event_time" => record.event_time,
      "metric_name" => record.metric_name,
      "metric_value" => record.metric_value,
      "threshold_value" => record.threshold_value,
      "comparison" => record.comparison,
      "triggered_at" => record.triggered_at,
      "timestamp" => record.triggered_at || record.created_at,
      "acknowledged_at" => record.acknowledged_at,
      "acknowledged_by" => record.acknowledged_by,
      "resolved_at" => record.resolved_at,
      "resolved_by" => record.resolved_by,
      "resolution_note" => record.resolution_note,
      "escalated_at" => record.escalated_at,
      "escalation_level" => record.escalation_level || 0,
      "escalation_reason" => record.escalation_reason,
      "notification_count" => record.notification_count || 0,
      "last_notification_at" => record.last_notification_at,
      "suppressed_until" => record.suppressed_until,
      "metadata" => record.metadata || %{},
      "tags" => record.tags || [],
      "created_at" => record.created_at,
      "updated_at" => record.updated_at
    }
  end

  defp value_to_string(nil), do: nil
  defp value_to_string(val) when is_binary(val), do: val
  defp value_to_string(val) when is_atom(val), do: Atom.to_string(val)
  defp value_to_string(val), do: to_string(val)

  def srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end
end
