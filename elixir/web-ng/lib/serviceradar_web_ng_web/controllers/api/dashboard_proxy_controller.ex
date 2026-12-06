defmodule ServiceRadarWebNGWeb.Api.DashboardProxyController do
  @moduledoc """
  Generic, manifest-declared control-plane API proxy for browser dashboard packages.

  Routes `/api/dashboards/:slug/proxy/*path` against the enabled dashboard package's
  validated `manifest.api_proxy` declaration so any API-backed dashboard package can
  consume external or internal HTTPS APIs without hardcoding routes in ServiceRadar.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards.Packages
  alias ServiceRadarWebNG.Dashboards.Proxy
  alias ServiceRadarWebNG.RBAC

  plug(:put_json_format)

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  def proxy(conn, %{"slug" => slug, "path" => path_segments}) do
    accept = extract_accept_header(conn)

    with :ok <- require_authenticated(conn),
         {:ok, instance, api_proxy} <- resolve_proxy_instance(conn, slug),
         {:ok, route} <- Proxy.resolve_route(api_proxy, conn.method, path_segments, conn.request_path),
         :ok <- require_permission(conn, route.required_permission),
         {:ok, query_string} <- Proxy.validate_query_string(conn.query_string),
         {:ok, upstream} <- Proxy.resolve_upstream(api_proxy, instance.settings || %{}),
         {:ok, body} <- encode_request_body(conn, route.method) do
      case Proxy.forward(route, upstream, query_string: query_string, body: body, accept: accept) do
        {:ok, %{status: 204}} ->
          send_resp(conn, 204, "")

        {:ok, %{status: status, content_type: content_type, body: resp_body}} ->
          conn
          |> put_resp_header("content-type", content_type)
          |> put_resp_header("cache-control", "no-store")
          |> send_resp(status, resp_body)

        {:error, :upstream_timeout} ->
          conn
          |> put_status(:gateway_timeout)
          |> json(%{error: "dashboard_upstream_timeout"})

        {:error, :upstream_unavailable} ->
          conn
          |> put_status(:bad_gateway)
          |> json(%{error: "dashboard_upstream_unavailable"})
      end
    else
      {:error, :not_configured} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "dashboard_proxy_not_configured"})

      {:error, :invalid_upstream_url} ->
        conn
        |> put_status(:bad_gateway)
        |> json(%{error: "dashboard_upstream_invalid"})

      {:error, :host_not_allowed} ->
        conn
        |> put_status(:bad_gateway)
        |> json(%{error: "dashboard_upstream_host_not_allowed"})

      {:error, :invalid_query} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_query"})

      {:error, :invalid_body} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_body"})

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_proxy_instance(conn, slug) do
    scope = conn.assigns[:current_scope]

    resolver =
      Application.get_env(
        :serviceradar_web_ng,
        :dashboard_proxy_instance_resolver,
        &default_instance_resolver/2
      )

    with {:ok, instance} <- resolver.(slug, scope),
         package when is_map(package) <- Map.get(instance, :dashboard_package),
         true <- package_enabled?(package),
         true <- "api.proxy" in (Map.get(package, :capabilities) || []),
         api_proxy when is_map(api_proxy) <- get_in(Map.get(package, :manifest) || %{}, ["api_proxy"]) do
      {:ok, instance, api_proxy}
    else
      _ -> {:error, :not_found}
    end
  end

  defp default_instance_resolver(slug, scope) do
    Packages.get_enabled_instance_by_slug(slug, scope: scope)
  end

  defp package_enabled?(%{status: :enabled}), do: true
  defp package_enabled?(%{status: "enabled"}), do: true
  defp package_enabled?(_), do: false

  defp put_json_format(conn, _opts), do: put_format(conn, "json")

  defp extract_accept_header(conn) do
    case get_req_header(conn, "accept") do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end

  defp encode_request_body(conn, method) when method in [:post, :patch] do
    case conn.body_params do
      %Plug.Conn.Unfetched{} ->
        {:ok, "{}"}

      params when is_map(params) ->
        case Jason.encode(params) do
          {:ok, encoded} -> {:ok, encoded}
          {:error, _} -> {:error, :invalid_body}
        end

      _ ->
        {:error, :invalid_body}
    end
  end

  defp encode_request_body(_conn, _method), do: {:ok, nil}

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
