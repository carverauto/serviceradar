defmodule ServiceRadarWebNGWeb.Api.NcmCredentialController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for inspecting a device's
  effective NCM credential rule, running an NCM access test, and creating a
  device-specific unified CNPG credential override.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Ncm

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  def effective_credential(conn, %{"device_uid" => device_uid} = params) do
    opts =
      []
      |> maybe_put_opt(:operation, params["operation"])
      |> maybe_put_opt(:port, params["port"])

    case Ncm.effective_credential_for_device(conn.assigns[:current_scope], device_uid, opts) do
      {:ok, summary} ->
        conn |> put_status(:ok) |> json(%{"data" => stringify_summary(summary)})

      error ->
        handle_error(conn, error)
    end
  end

  def test_access(conn, %{"device_uid" => device_uid} = params) do
    opts = maybe_put_opt([], :port, params["port"])

    case Ncm.test_device_access(conn.assigns[:current_scope], device_uid, opts) do
      {:ok, result} ->
        conn
        |> put_status(:accepted)
        |> json(%{
          "data" => %{
            "execution_id" => result.execution.id,
            "state" => result.execution.state,
            "target_ids" => Enum.map(result.targets, & &1.id),
            "effective_rule" => result.effective_rule,
            "fallback_rules" => result.fallback_rules
          }
        })

      error ->
        handle_error(conn, error)
    end
  end

  def create_override(conn, %{"device_uid" => device_uid} = params) do
    attrs = Map.delete(params, "device_uid")

    case Ncm.create_device_credential_override(conn.assigns[:current_scope], device_uid, attrs) do
      {:ok, created} ->
        conn |> put_status(:created) |> json(%{"data" => stringify_keys(created)})

      error ->
        handle_error(conn, error)
    end
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, _key, ""), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp stringify_summary(summary) do
    %{
      "device_uid" => summary.device_uid,
      "operation" => summary.operation,
      "port" => summary.port,
      "effective_rule" => summary.effective_rule,
      "fallback_rules" => summary.fallback_rules
    }
  end

  defp stringify_keys(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp handle_error(conn, {:error, :forbidden}) do
    conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})
  end

  defp handle_error(conn, {:error, %Ash.Error.Forbidden{}}) do
    conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})
  end

  defp handle_error(conn, {:error, reason}) do
    conn |> put_status(:unprocessable_entity) |> json(%{"error" => inspect(reason)})
  end
end
