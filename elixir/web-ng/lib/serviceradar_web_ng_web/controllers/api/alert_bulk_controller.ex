defmodule ServiceRadarWebNGWeb.Api.AlertBulkController do
  @moduledoc """
  HTTP/JSON API for bulk alert acknowledgement, snooze, and unsnooze.

  * `POST /api/v1/alerts/bulk/acknowledge` (`observability.alerts.manage`)
  * `POST /api/v1/alerts/bulk/snooze` (`observability.alerts.manage`)
  * `POST /api/v1/alerts/bulk/unsnooze` (`observability.alerts.manage`)
  * `POST /api/mobile/v1/alerts/bulk/acknowledge` (`mobile` scope)
  * `POST /api/mobile/v1/alerts/bulk/snooze` (`mobile` scope)
  * `POST /api/mobile/v1/alerts/bulk/unsnooze` (`mobile` scope)
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AlertActions

  @doc "POST /api/v1/alerts/bulk/acknowledge"
  def acknowledge(conn, params), do: run_bulk(conn, :acknowledge, params, custom_snooze?: true)

  @doc "POST /api/v1/alerts/bulk/snooze"
  def snooze(conn, params), do: run_bulk(conn, :snooze, params, custom_snooze?: true)

  @doc "POST /api/v1/alerts/bulk/unsnooze"
  def unsnooze(conn, params), do: run_bulk(conn, :unsnooze, params, custom_snooze?: true)

  @doc "POST /api/mobile/v1/alerts/bulk/acknowledge"
  def mobile_acknowledge(conn, params), do: run_bulk(conn, :acknowledge, params, custom_snooze?: false)

  @doc "POST /api/mobile/v1/alerts/bulk/snooze"
  def mobile_snooze(conn, params), do: run_bulk(conn, :snooze, params, custom_snooze?: false)

  @doc "POST /api/mobile/v1/alerts/bulk/unsnooze"
  def mobile_unsnooze(conn, params), do: run_bulk(conn, :unsnooze, params, custom_snooze?: false)

  defp run_bulk(conn, action, params, opts) do
    with {:ok, scope} <- current_user_scope(conn),
         {:ok, ids} <- extract_ids(params),
         {:ok, action_opts} <- build_action_opts(action, params, opts),
         {:ok, result} <- AlertActions.bulk(scope, action, ids, action_opts) do
      json(conn, %{
        "succeeded" => result.succeeded,
        "failed" =>
          Enum.map(result.failed, fn {id, reason} ->
            %{"id" => id, "reason" => reason}
          end)
      })
    else
      {:error, :unauthorized} ->
        send_error(conn, :unauthorized, "unauthorized", "Authentication required")

      {:error, :not_authorized} ->
        send_error(conn, :forbidden, "forbidden", AlertActions.describe_error(:not_authorized))

      {:error, {:invalid_request, code, message}} ->
        send_error(conn, :bad_request, code, message)

      {:error, reason} when reason in [:empty_selection, :invalid_duration] ->
        send_error(conn, :bad_request, Atom.to_string(reason), AlertActions.describe_error(reason))

      {:error, {:selection_too_large, _limit} = reason} ->
        send_error(conn, :bad_request, "selection_too_large", AlertActions.describe_error(reason))
    end
  end

  defp current_user_scope(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) -> {:ok, scope}
      _ -> {:error, :unauthorized}
    end
  end

  defp extract_ids(params) when is_map(params) do
    raw = Map.get(params, "alert_ids") || Map.get(params, "ids")

    cond do
      not is_list(raw) ->
        {:error, {:invalid_request, "invalid_alert_ids", "alert_ids must be a non-empty array of alert UUIDs"}}

      not Enum.all?(raw, &is_binary/1) ->
        {:error, {:invalid_request, "invalid_alert_ids", "alert_ids must be strings"}}

      true ->
        {:ok, raw}
    end
  end

  defp extract_ids(_), do: {:error, {:invalid_request, "invalid_request", "Expected a JSON object"}}

  defp build_action_opts(:snooze, params, opts) do
    snooze_params =
      if Keyword.get(opts, :custom_snooze?, true) do
        Map.take(params, ["duration", "custom_minutes"])
      else
        Map.take(params, ["duration"])
      end

    case AlertActions.snooze_seconds(snooze_params) do
      {:ok, seconds} ->
        {:ok, [source: :api, seconds: seconds, note: params["note"]]}

      :error ->
        durations = Enum.map_join(AlertActions.snooze_options(), ", ", & &1.value)

        msg =
          if Keyword.get(opts, :custom_snooze?, true) do
            "duration must be one of #{durations}, or custom with custom_minutes (#{AlertActions.min_custom_snooze_minutes()}..#{AlertActions.max_custom_snooze_minutes()})"
          else
            "duration must be one of #{durations}"
          end

        {:error, {:invalid_request, "invalid_duration", msg}}
    end
  end

  defp build_action_opts(_action, params, _opts) do
    {:ok, [source: :api, note: params["note"]]}
  end

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end
