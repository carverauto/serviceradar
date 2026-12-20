defmodule ServiceRadarWebNGWeb.Plugs.ControlPlaneRuntimeAuth do
  @moduledoc """
  Authenticates requests to the cluster-only control-plane runtime listener.

  The caller credential is accepted only from
  `X-ServiceRadar-Control-Plane-Authorization`. The standard `Authorization`
  header remains reserved for Kubernetes API authentication when the control
  plane reaches this listener through the pod proxy.

  Media, storage entitlement, and media-worker routes each require a domain-separated
  installed credential and an exact deployment reference and purpose generation.
  The read-grant route also accepts the integrity credential. Its generation header
  excludes every other purpose's generation header.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadarWebNG.ControlPlaneRuntimeAccess

  @authorization_header "x-serviceradar-control-plane-authorization"
  @deployment_header "x-serviceradar-deployment-ref"
  @media_generation_header "x-serviceradar-media-generation"
  @entitlement_generation_header "x-serviceradar-entitlement-generation"
  @media_worker_generation_header "x-serviceradar-media-worker-generation"
  @integrity_generation_header "x-serviceradar-integrity-generation"

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    # Plug.Router decodes segments before matching; authentication must select
    # the same purpose for encoded and literal spellings of a route.
    path = Enum.map(conn.path_info, &URI.decode/1)

    with true <- exclusive_integrity_generation?(conn),
         ["Bearer " <> presented_token] <- get_req_header(conn, @authorization_header),
         {:ok, private_key, installation} <- authenticate(conn, path, presented_token) do
      put_private(conn, private_key, installation)
    else
      _invalid_authentication -> reject(conn)
    end
  end

  defp authenticate(conn, ["v1", "storage" | _rest], token) do
    with [reference] <- get_req_header(conn, @deployment_header),
         [generation] <- get_req_header(conn, @entitlement_generation_header),
         {:ok, installation} <-
           ControlPlaneRuntimeAccess.authenticate(:entitlements, token, {reference, generation}) do
      {:ok, :control_plane_entitlement_installation, installation}
    else
      _invalid_installation -> :error
    end
  end

  defp authenticate(conn, ["v1", "media", "workers", "read-grants"], token) do
    case get_req_header(conn, @integrity_generation_header) do
      [] -> authenticate_worker(conn, :media_worker, @media_worker_generation_header, token)
      _present -> authenticate_worker(conn, :integrity, @integrity_generation_header, token)
    end
  end

  defp authenticate(conn, ["v1", "media", "workers" | _rest], token) do
    authenticate_worker(conn, :media_worker, @media_worker_generation_header, token)
  end

  defp authenticate(conn, ["v1", scope | _rest], token) when scope == "media" or scope == "archive-bindings" do
    with [reference] <- get_req_header(conn, @deployment_header),
         [generation] <- get_req_header(conn, @media_generation_header),
         {:ok, installation} <-
           ControlPlaneRuntimeAccess.authenticate(:media, token, {reference, generation}) do
      {:ok, :control_plane_media_installation, installation}
    else
      _invalid_installation -> :error
    end
  end

  defp authenticate(_conn, _path, token) do
    case ControlPlaneRuntimeAccess.authenticate(:account, token, nil) do
      {:ok, installation} -> {:ok, :control_plane_media_installation, installation}
      :error -> :error
    end
  end

  defp authenticate_worker(conn, purpose, generation_header, token) do
    with [reference] <- get_req_header(conn, @deployment_header),
         [generation] <- get_req_header(conn, generation_header),
         {:ok, installation} <- ControlPlaneRuntimeAccess.authenticate(purpose, token, {reference, generation}) do
      {:ok, :control_plane_media_worker_installation, installation}
    else
      _invalid_installation -> :error
    end
  end

  defp exclusive_integrity_generation?(conn) do
    get_req_header(conn, @integrity_generation_header) == [] or
      Enum.all?(
        [@media_generation_header, @entitlement_generation_header, @media_worker_generation_header],
        &(get_req_header(conn, &1) == [])
      )
  end

  defp reject(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(%{status: "unauthorized"}))
    |> halt()
  end
end
