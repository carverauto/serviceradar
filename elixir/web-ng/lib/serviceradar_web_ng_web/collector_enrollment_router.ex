defmodule ServiceRadarWebNGWeb.CollectorEnrollmentRouter do
  @moduledoc """
  Dedicated internal HTTPS router for collector enrollment and mTLS renewal.

  Exposes only the attested enrollment endpoint, the mTLS renewal endpoint, and
  a lightweight health check so no unrelated web-ng routes are reachable on the
  TLS listener.
  """

  use Plug.Router

  alias ServiceRadarWebNGWeb.Api.CollectorEnrollmentController

  plug Plug.RequestId

  plug Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason

  plug :match
  plug :dispatch

  get "/health" do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, "ok")
  end

  post "/api/collectors/enroll/attested" do
    conn = ensure_params(conn)
    CollectorEnrollmentController.call(conn, CollectorEnrollmentController.init(:enroll_attested))
  end

  post "/api/collectors/renew" do
    conn = ensure_params(conn)
    CollectorEnrollmentController.call(conn, CollectorEnrollmentController.init(:renew))
  end

  match _ do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{"error" => "not_found"}))
  end

  defp ensure_params(%Plug.Conn{params: %Plug.Conn.Unfetched{}} = conn), do: Plug.Conn.fetch_query_params(conn)

  defp ensure_params(conn), do: conn
end
