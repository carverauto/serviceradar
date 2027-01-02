defmodule ServiceRadarWebNGWeb.Api.GeocodeController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for forward-geocoding address
  autocomplete (`GET /api/v2/geocode/suggest`).

  Delegates provider selection, validation, and egress-proxied HTTP calls to
  `ServiceRadarWebNG.Geo.Geocoder`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Geo.Geocoder
  alias ServiceRadarWebNG.RBAC

  @permission "devices.view"

  @doc "GET /api/v2/geocode/suggest?q=..."
  def suggest(conn, params) do
    scope = conn.assigns[:current_scope]

    cond do
      is_nil(scope) or is_nil(scope.user) ->
        conn
        |> put_status(:unauthorized)
        |> json(%{"error" => "unauthorized", "message" => "Authentication required"})

      not RBAC.can?(scope, @permission) ->
        conn
        |> put_status(:forbidden)
        |> json(%{"error" => "forbidden", "message" => "Insufficient permissions"})

      true ->
        case Map.get(params, "q") do
          query when is_binary(query) ->
            run_suggest(conn, query, scope)

          _ ->
            conn
            |> put_status(:bad_request)
            |> json(%{"error" => "invalid_query", "message" => "Query parameter 'q' is required"})
        end
    end
  end

  defp run_suggest(conn, query, scope) do
    case geocoder().suggest(query, scope: scope) do
      {:ok, suggestions} ->
        json(conn, %{"suggestions" => suggestions})

      {:error, :rate_limited} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{"error" => "rate_limited", "message" => "Geocoding provider rate limit reached"})

      {:error, :timeout} ->
        conn
        |> put_status(:bad_gateway)
        |> json(%{"error" => "timeout", "message" => "Geocoding request timed out"})

      {:error, :upstream_error} ->
        conn
        |> put_status(:bad_gateway)
        |> json(%{"error" => "upstream_error", "message" => "Geocoding service unavailable"})
    end
  end

  defp geocoder do
    Application.get_env(:serviceradar_web_ng, :geocoder_service, Geocoder)
  end
end
