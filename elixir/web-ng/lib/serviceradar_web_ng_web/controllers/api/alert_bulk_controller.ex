defmodule ServiceRadarWebNGWeb.Api.AlertBulkController do
  @moduledoc """
  HTTP/JSON API for bulk alert acknowledgement, snooze, and unsnooze.

  * `POST /api/v1/alerts/bulk/acknowledge` (`observability.alerts.manage`)
  * `POST /api/v1/alerts/bulk/snooze` (`observability.alerts.manage`)
  * `POST /api/v1/alerts/bulk/unsnooze` (`observability.alerts.manage`)
  * `POST /api/mobile/v1/alerts/bulk/acknowledge` (`mobile` scope, same contract)
  * `POST /api/mobile/v1/alerts/bulk/snooze` (`mobile` scope, same contract)
  * `POST /api/mobile/v1/alerts/bulk/unsnooze` (`mobile` scope, same contract)
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AlertActions
  alias ServiceRadarWebNGWeb.Api.RequireJsonObjectBody

  @custom_snooze_value AlertActions.custom_snooze_value()
  @action_keys %{
    acknowledge: ~w(alert_ids note),
    snooze: ~w(alert_ids duration custom_minutes note),
    unsnooze: ~w(alert_ids)
  }

  plug RequireJsonObjectBody

  @doc "POST /api/v1/alerts/bulk/acknowledge and /api/mobile/v1/alerts/bulk/acknowledge"
  def acknowledge(conn, _params), do: run_bulk(conn, :acknowledge)

  @doc "POST /api/v1/alerts/bulk/snooze and /api/mobile/v1/alerts/bulk/snooze"
  def snooze(conn, _params), do: run_bulk(conn, :snooze)

  @doc "POST /api/v1/alerts/bulk/unsnooze and /api/mobile/v1/alerts/bulk/unsnooze"
  def unsnooze(conn, _params), do: run_bulk(conn, :unsnooze)

  defp run_bulk(conn, action) do
    params = RequireJsonObjectBody.json_body(conn)

    with {:ok, scope} <- current_user_scope(conn),
         :ok <- reject_unknown_keys(params, Map.fetch!(@action_keys, action)),
         {:ok, ids} <- extract_ids(params),
         {:ok, note} <- extract_note(params),
         {:ok, action_opts} <- build_action_opts(action, params, note),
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

  defp reject_unknown_keys(params, allowed) do
    case params |> Map.keys() |> Enum.reject(&(&1 in allowed)) |> Enum.sort() do
      [] -> :ok
      unknown -> {:error, {:invalid_request, "unknown_fields", "Unknown request fields: #{Enum.join(unknown, ", ")}"}}
    end
  end

  defp extract_ids(params) when is_map(params) do
    case Map.get(params, "alert_ids") do
      [] ->
        {:error, :empty_selection}

      raw when is_list(raw) ->
        raw
        |> Enum.reduce_while({:ok, []}, fn id, {:ok, acc} ->
          case cast_uuid(id) do
            {:ok, uuid} ->
              {:cont, {:ok, [uuid | acc]}}

            :error ->
              {:halt,
               {:error, {:invalid_request, "invalid_alert_ids", "alert_ids must contain valid 36-character UUIDs"}}}
          end
        end)
        |> case do
          {:ok, uuids} -> {:ok, uuids |> Enum.reverse() |> Enum.uniq()}
          error -> error
        end

      _other ->
        {:error, {:invalid_request, "invalid_alert_ids", "alert_ids must be a non-empty array of alert UUIDs"}}
    end
  end

  defp cast_uuid(value) when is_binary(value) and byte_size(value) == 36 do
    Ecto.UUID.cast(value)
  end

  defp cast_uuid(_value), do: :error

  defp extract_note(%{"note" => note}) when is_binary(note), do: {:ok, note}

  defp extract_note(%{"note" => _}), do: {:error, {:invalid_request, "invalid_note", "note must be a string"}}

  defp extract_note(_params), do: {:ok, nil}

  defp build_action_opts(:snooze, %{"duration" => duration, "custom_minutes" => _}, _note)
       when duration != @custom_snooze_value do
    message = "custom_minutes is accepted only with duration #{@custom_snooze_value}"
    {:error, {:invalid_request, "invalid_duration", message}}
  end

  defp build_action_opts(:snooze, params, note) do
    case AlertActions.snooze_seconds(Map.take(params, ["duration", "custom_minutes"])) do
      {:ok, seconds} ->
        {:ok, [source: :api, seconds: seconds, note: note]}

      :error ->
        durations = Enum.map_join(AlertActions.snooze_options(), ", ", & &1.value)

        msg =
          "duration must be one of #{durations}, or custom with custom_minutes (#{AlertActions.min_custom_snooze_minutes()}..#{AlertActions.max_custom_snooze_minutes()})"

        {:error, {:invalid_request, "invalid_duration", msg}}
    end
  end

  defp build_action_opts(_action, _params, note) do
    {:ok, [source: :api, note: note]}
  end

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end
