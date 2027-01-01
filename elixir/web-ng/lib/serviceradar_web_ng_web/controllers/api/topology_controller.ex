defmodule ServiceRadarWebNGWeb.Api.TopologyController do
  @moduledoc """
  JSON API controller for topology analysis helpers.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.NetworkDiscovery.RouteAnalyzer
  alias ServiceRadar.NetworkDiscovery.TopologyReplay
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNG.Topology.GodViewStream

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @doc """
  GET /api/v1/topology/replay

  Query params:
    - start (ISO8601 timestamp, optional; defaults to 24 hours before end)
    - end (ISO8601 timestamp, optional; defaults to now)
    - limit (positive integer, optional; defaults to 120, capped at 240)
  """
  def replay(conn, params) do
    scope = conn.assigns[:current_scope]

    with :ok <- require_authenticated_scope(scope),
         {:ok, payload} <- replay_service().list_frames(scope, params) do
      json(conn, %{"data" => attach_live_frame(payload)})
    else
      {:error, {:invalid_request, message}} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => "invalid_request", "message" => message})

      {:error, :unauthorized} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{"error" => "unauthorized"})

      {:error, :forbidden} ->
        conn
        |> put_status(:forbidden)
        |> json(%{"error" => "forbidden"})
    end
  end

  defp require_authenticated_scope(%Scope{user: user}) when not is_nil(user), do: :ok
  defp require_authenticated_scope(_), do: {:error, :unauthorized}

  defp replay_service do
    Application.get_env(:serviceradar_web_ng, :topology_replay_service, TopologyReplay)
  end

  defp attach_live_frame(payload) when is_map(payload) do
    if Map.has_key?(payload, :live) or Map.has_key?(payload, "live") do
      payload
    else
      live_provider =
        Application.get_env(
          :serviceradar_web_ng,
          :topology_replay_live_provider,
          &GodViewStream.live_replay_frame/0
        )

      Map.put(payload, :live, live_provider.())
    end
  end

  @doc """
  POST /api/admin/topology/route-analysis

  Body:
    - source_device_id (string, required)
    - destination_ip (string, required)
    - routes_by_device (map, required)
    - max_hops (integer, optional)
  """
  def route_analysis(conn, params) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.networks.manage"),
         {:ok, request} <- normalize_route_analysis_request(params),
         {:ok, result} <-
           RouteAnalyzer.analyze(
             request.routes_by_device,
             request.source_device_id,
             request.destination_ip,
             max_hops: request.max_hops
           ) do
      json(conn, %{result: route_analysis_json(result)})
    else
      {:error, :invalid_request, message} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", message: message})

      {:error, :invalid_ipv4} ->
        conn
        |> put_status(:bad_request)
        |> json(%{
          error: "invalid_request",
          message: "destination_ip must be a valid IPv4 address"
        })

      {:error, :invalid_arguments} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", message: "invalid route analysis arguments"})

      {:error, :unauthorized} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{error: "unauthorized"})

      {:error, :forbidden} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "forbidden"})
    end
  end

  defp normalize_route_analysis_request(params) when is_map(params) do
    source_device_id =
      params
      |> Map.get("source_device_id", Map.get(params, "start_device_id"))
      |> normalize_non_empty_string()

    destination_ip = params |> Map.get("destination_ip") |> normalize_non_empty_string()
    routes_by_device = params |> Map.get("routes_by_device") |> normalize_routes_by_device()

    cond do
      is_nil(source_device_id) ->
        {:error, :invalid_request, "source_device_id is required"}

      is_nil(destination_ip) ->
        {:error, :invalid_request, "destination_ip is required"}

      is_nil(routes_by_device) ->
        {:error, :invalid_request, "routes_by_device map is required"}

      true ->
        {:ok,
         %{
           source_device_id: source_device_id,
           destination_ip: destination_ip,
           routes_by_device: routes_by_device,
           max_hops: normalize_max_hops(Map.get(params, "max_hops"))
         }}
    end
  end

  defp normalize_route_analysis_request(_), do: {:error, :invalid_request, "request body is required"}

  defp normalize_routes_by_device(value) when is_map(value), do: value
  defp normalize_routes_by_device(_), do: nil

  defp normalize_non_empty_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_non_empty_string(_), do: nil

  defp normalize_max_hops(value) when is_integer(value) and value > 0, do: value

  defp normalize_max_hops(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> 16
    end
  end

  defp normalize_max_hops(_), do: 16

  defp route_analysis_json(result) when is_map(result) do
    result
    |> Map.update(:status, "unknown", &to_string/1)
    |> Map.update(:hops, [], fn hops -> Enum.map(hops, &hop_json/1) end)
  end

  defp hop_json(hop) when is_map(hop) do
    Map.update(hop, :ecmp_branches, [], fn branches ->
      Enum.map(branches, fn branch ->
        %{
          target_device_id: Map.get(branch, :target_device_id) || Map.get(branch, "target_device_id"),
          next_hop_ip: Map.get(branch, :next_hop_ip) || Map.get(branch, "next_hop_ip"),
          interface: Map.get(branch, :interface) || Map.get(branch, "interface")
        }
      end)
    end)
  end

  defp hop_json(_), do: %{}

  defp require_authenticated(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} when not is_nil(user) -> :ok
      _ -> {:error, :unauthorized}
    end
  end

  defp require_permission(conn, permission) do
    scope = conn.assigns[:current_scope]
    if RBAC.can?(scope, permission), do: :ok, else: {:error, :forbidden}
  end
end
